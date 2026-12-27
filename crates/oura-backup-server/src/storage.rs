use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use flate2::read::GzDecoder;
use rusqlite::{Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

/// Maximum decompressed SQLite size accepted during verification (512 MiB).
const MAX_DECOMPRESSED_BYTES: u64 = 512 * 1024 * 1024;

/// RAII cleanup guard ensuring temporary/staging files are removed on any failure or panic.
struct TempFileGuard {
    path: Option<PathBuf>,
}

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    fn path(&self) -> &Path {
        self.path.as_deref().expect("guard already disarmed")
    }

    fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(p) = self.path.take() {
            let _ = fs::remove_file(&p);
            for suffix in ["-wal", "-shm", "-journal"] {
                let mut sidecar = p.as_os_str().to_os_string();
                sidecar.push(suffix);
                let _ = fs::remove_file(PathBuf::from(sidecar));
            }
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct SnapshotMeta {
    pub id: String,
    pub filename: String,
    pub created_unix: i64,
    pub compressed_bytes: u64,
    pub db_bytes: u64,
    pub sha256: String,
    pub db_sha256: String,
    pub event_count: i64,
    pub workout_count: i64,
    pub device_serial: Option<String>,
    pub device_id: Option<String>,
    pub app_version: Option<String>,
    pub schema_version: Option<String>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Manifest {
    pub version: u32,
    pub snapshots: Vec<SnapshotMeta>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct InspectReport {
    pub db_bytes: u64,
    pub db_sha256: String,
    pub integrity: String,
    pub event_count: i64,
    pub workout_count: i64,
    pub device_serial: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct UploadHeaders {
    pub expected_sha256: Option<String>,
    pub expected_db_sha256: Option<String>,
    pub device_id: Option<String>,
    pub app_version: Option<String>,
    pub schema_version: Option<String>,
}

/// Thread-safe, atomic snapshot vault on disk (designed to sit on a ZFS dataset).
pub struct BackupStore {
    data_dir: PathBuf,
    subdir: String,
    retain: usize,
    write_lock: Mutex<()>,
    /// Optional simulated disk quota (bytes) used to deterministically test ENOSPC recovery.
    disk_budget_bytes: Option<u64>,
}

impl BackupStore {
    pub fn new(data_dir: PathBuf, retain: usize) -> Result<Self> {
        Self::new_in_subdir(data_dir, "snapshots", retain)
    }

    pub fn new_in_subdir(
        data_dir: PathBuf,
        subdir: impl Into<String>,
        retain: usize,
    ) -> Result<Self> {
        let subdir = subdir.into();
        let snaps = data_dir.join(&subdir);
        let staging = snaps.join(".staging");
        fs::create_dir_all(&staging)
            .with_context(|| format!("creating {}", staging.display()))?;

        // Sweep any orphaned staging files left behind by a previous crash or ENOSPC.
        if let Ok(entries) = fs::read_dir(&staging) {
            for entry in entries.flatten() {
                if entry.path().is_file() {
                    let _ = fs::remove_file(entry.path());
                }
            }
        }

        Ok(Self {
            data_dir,
            subdir,
            retain: retain.max(1),
            write_lock: Mutex::new(()),
            disk_budget_bytes: None,
        })
    }

    /// Cap simulated available disk space inside `snapshots_dir()` (for ENOSPC tests).
    pub fn with_disk_budget_bytes(mut self, max_bytes: u64) -> Self {
        self.disk_budget_bytes = Some(max_bytes);
        self
    }

    pub fn snapshots_dir(&self) -> PathBuf {
        self.data_dir.join(&self.subdir)
    }

    fn staging_dir(&self) -> PathBuf {
        self.snapshots_dir().join(".staging")
    }

    fn manifest_path(&self) -> PathBuf {
        self.snapshots_dir().join("manifest.json")
    }

    fn key_bundle_path(&self) -> PathBuf {
        self.data_dir.join("key-bundle.enc.json")
    }

    /// Validate, verify SQLite integrity, and atomically commit a gzip-compressed SQLite backup.
    ///
    /// Both the uncompressed SQLite staging check and the compressed snapshot write
    /// recover from `ENOSPC` / `SQLITE_FULL` by pruning **one oldest snapshot at a time**
    /// (always preserving at least the newest prior good snapshot until the new upload commits).
    pub fn store_backup(
        &self,
        gzip_bytes: &[u8],
        headers: UploadHeaders,
    ) -> Result<SnapshotMeta> {
        if gzip_bytes.is_empty() {
            return Err(anyhow!("empty backup payload"));
        }

        let actual_sha = hex::encode(Sha256::digest(gzip_bytes));
        if let Some(expected) = headers.expected_sha256.as_deref() {
            if !expected.trim().eq_ignore_ascii_case(&actual_sha) {
                return Err(anyhow!(
                    "compressed SHA-256 mismatch: expected {expected}, got {actual_sha}"
                ));
            }
        }

        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default();
        let created_unix = now.as_secs() as i64;
        let nonce = now.subsec_nanos();
        let short_sha = &actual_sha[..12];

        // Serialize staging, pruning, and commit under write_lock so ENOSPC recovery
        // cannot race with another upload.
        let _guard = self.write_lock.lock().expect("write lock poisoned");
        let mut manifest = self.load_manifest_unlocked()?;

        // 1. Decompress into staging & verify SQLite integrity. Because the uncompressed
        //    staging copy is larger than the `.sqlite.gz` file, it is typically the first
        //    operation to hit ENOSPC on a nearly full disk — prune one oldest snapshot at
        //    a time until it fits (always keeping >= 1 prior good snapshot).
        let report = loop {
            let staged_guard = TempFileGuard::new(
                self.staging_dir()
                    .join(format!("verify-{created_unix}-{nonce}-{short_sha}.sqlite")),
            );
            let avail_budget = self.available_budget_bytes();
            match decompress_and_verify(
                gzip_bytes,
                staged_guard.path(),
                headers.expected_db_sha256.as_deref(),
                avail_budget,
            ) {
                Ok(report) => {
                    drop(staged_guard);
                    break report;
                }
                Err(err) if is_enospc(&err) && manifest.snapshots.len() > 1 => {
                    drop(staged_guard);
                    self.prune_one_oldest_unlocked(&mut manifest);
                    let _ = self.save_manifest_unlocked(&manifest);
                }
                Err(err) => return Err(err),
            }
        };

        let base_id = format!("{created_unix}-{short_sha}");
        let id = if manifest.snapshots.iter().any(|s| s.id == base_id) {
            format!("{base_id}-{nonce}")
        } else {
            base_id
        };
        let filename = format!("{id}.sqlite.gz");
        let final_path = self.snapshots_dir().join(&filename);
        let tmp_gz = self.staging_dir().join(format!("{filename}.tmp"));

        // 2. Write compressed snapshot atomically, also pruning one oldest snapshot at a
        //    time if ENOSPC occurs (still preserving at least 1 prior good snapshot).
        loop {
            let avail_budget = self.available_budget_bytes();
            match write_file_atomic_with_budget(&tmp_gz, &final_path, gzip_bytes, avail_budget) {
                Ok(()) => break,
                Err(err) if is_enospc(&err) && manifest.snapshots.len() > 1 => {
                    self.prune_one_oldest_unlocked(&mut manifest);
                    let _ = self.save_manifest_unlocked(&manifest);
                }
                Err(err) => return Err(err),
            }
        }

        // Point latest.sqlite.gz at the new snapshot via hardlink (zero extra disk blocks),
        // falling back to atomic copy only on filesystems that don't support hardlinks.
        let latest_tmp = self.staging_dir().join("latest.sqlite.gz.tmp");
        let latest_path = self.snapshots_dir().join("latest.sqlite.gz");
        link_or_copy_atomic(&final_path, &latest_tmp, &latest_path, gzip_bytes)?;

        let meta = SnapshotMeta {
            id,
            filename,
            created_unix,
            compressed_bytes: gzip_bytes.len() as u64,
            db_bytes: report.db_bytes,
            sha256: actual_sha,
            db_sha256: report.db_sha256,
            event_count: report.event_count,
            workout_count: report.workout_count,
            device_serial: report.device_serial,
            device_id: headers.device_id,
            app_version: headers.app_version,
            schema_version: headers.schema_version,
        };

        manifest.version = 1;
        manifest.snapshots.insert(0, meta.clone());
        while manifest.snapshots.len() > self.retain {
            self.prune_one_oldest_unlocked(&mut manifest);
        }
        self.save_manifest_unlocked(&manifest)?;
        Ok(meta)
    }

    /// Delete exactly ONE oldest snapshot from disk and manifest.
    fn prune_one_oldest_unlocked(&self, manifest: &mut Manifest) -> bool {
        if let Some(old) = manifest.snapshots.pop() {
            let old_path = self.snapshots_dir().join(&old.filename);
            let _ = fs::remove_file(old_path);
            tracing::warn!(pruned_id = %old.id, remaining = manifest.snapshots.len(), "pruned oldest snapshot");
            true
        } else {
            false
        }
    }

    fn available_budget_bytes(&self) -> Option<u64> {
        let max = self.disk_budget_bytes?;
        let used = unique_bytes_in_dir(&self.snapshots_dir());
        Some(max.saturating_sub(used))
    }

    pub fn list_snapshots(&self) -> Result<Vec<SnapshotMeta>> {
        let _guard = self.write_lock.lock().expect("write lock poisoned");
        Ok(self.load_manifest_unlocked()?.snapshots)
    }

    pub fn load_snapshot(&self, id: &str) -> Result<(SnapshotMeta, Vec<u8>)> {
        let _guard = self.write_lock.lock().expect("write lock poisoned");
        let manifest = self.load_manifest_unlocked()?;

        let meta = if id == "latest" {
            manifest
                .snapshots
                .first()
                .cloned()
                .ok_or_else(|| anyhow!("no backups stored yet"))?
        } else {
            validate_snapshot_id(id)?;
            manifest
                .snapshots
                .iter()
                .find(|s| s.id == id)
                .cloned()
                .ok_or_else(|| anyhow!("backup {id:?} not found"))?
        };

        let path = self.snapshots_dir().join(&meta.filename);
        let bytes = fs::read(&path).with_context(|| format!("reading {}", path.display()))?;
        Ok((meta, bytes))
    }

    pub fn save_key_bundle(&self, body: &[u8]) -> Result<()> {
        if body.is_empty() || body.len() > 64 * 1024 {
            return Err(anyhow!("key bundle must be between 1 and 65536 bytes"));
        }
        // Validate it is well-formed JSON (encrypted envelope; server never inspects secrets).
        let val: serde_json::Value =
            serde_json::from_slice(body).context("key bundle must be valid JSON")?;
        if !val.is_object() {
            return Err(anyhow!("key bundle must be a JSON object"));
        }

        let _guard = self.write_lock.lock().expect("write lock poisoned");
        let tmp = self.staging_dir().join("key-bundle.enc.json.tmp");
        let dest = self.key_bundle_path();
        write_file_atomic_with_budget(&tmp, &dest, body, None)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&dest, fs::Permissions::from_mode(0o600));
        }
        Ok(())
    }

    pub fn load_key_bundle(&self) -> Result<Option<Vec<u8>>> {
        let _guard = self.write_lock.lock().expect("write lock poisoned");
        let path = self.key_bundle_path();
        if !path.exists() {
            return Ok(None);
        }
        let bytes = fs::read(&path).with_context(|| format!("reading {}", path.display()))?;
        Ok(Some(bytes))
    }

    fn load_manifest_unlocked(&self) -> Result<Manifest> {
        let path = self.manifest_path();
        if !path.exists() {
            return Ok(Manifest {
                version: 1,
                snapshots: Vec::new(),
            });
        }
        let raw = fs::read(&path).with_context(|| format!("reading {}", path.display()))?;
        serde_json::from_slice(&raw).with_context(|| format!("parsing {}", path.display()))
    }

    fn save_manifest_unlocked(&self, manifest: &Manifest) -> Result<()> {
        let bytes = serde_json::to_vec_pretty(manifest)?;
        let tmp = self.staging_dir().join("manifest.json.tmp");
        write_file_atomic_with_budget(&tmp, &self.manifest_path(), &bytes, None)
    }
}

/// Inspect a `.sqlite.gz` backup file on disk (used by CLI `inspect` subcommand).
pub fn inspect_gzip_backup(path: &Path) -> Result<InspectReport> {
    let gzip_bytes = fs::read(path).with_context(|| format!("reading {}", path.display()))?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let staged = TempFileGuard::new(std::env::temp_dir().join(format!("oura-inspect-{now}.sqlite")));
    decompress_and_verify(&gzip_bytes, staged.path(), None, None)
}

pub fn validate_snapshot_id(id: &str) -> Result<()> {
    if id.is_empty()
        || id.len() > 80
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        return Err(anyhow!("invalid snapshot id"));
    }
    Ok(())
}

fn decompress_and_verify(
    gzip_bytes: &[u8],
    staged_db: &Path,
    expected_db_sha256: Option<&str>,
    available_budget: Option<u64>,
) -> Result<InspectReport> {
    let mut decoder = GzDecoder::new(gzip_bytes);
    let mut out = File::create(staged_db)
        .with_context(|| format!("creating staging file {}", staged_db.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut total: u64 = 0;

    loop {
        let n = decoder
            .read(&mut buf)
            .context("decompressing gzip backup")?;
        if n == 0 {
            break;
        }
        total += n as u64;
        if total > MAX_DECOMPRESSED_BYTES {
            return Err(anyhow!("decompressed database exceeds safety limit"));
        }
        if let Some(budget) = available_budget {
            if total > budget {
                return Err(io::Error::from_raw_os_error(28).into());
            }
        }
        out.write_all(&buf[..n])?;
        hasher.update(&buf[..n]);
    }
    out.flush()?;
    drop(out);

    // Quick SQLite header magic check before opening.
    if total < 100 {
        return Err(anyhow!("decompressed payload is too small to be SQLite"));
    }
    let mut header = [0u8; 16];
    File::open(staged_db)?.read_exact(&mut header)?;
    if &header != b"SQLite format 3\0" {
        return Err(anyhow!("uploaded payload is not a SQLite 3 database"));
    }

    let db_sha256 = hex::encode(hasher.finalize());
    if let Some(expected) = expected_db_sha256 {
        if !expected.trim().eq_ignore_ascii_case(&db_sha256) {
            return Err(anyhow!(
                "uncompressed DB SHA-256 mismatch: expected {expected}, got {db_sha256}"
            ));
        }
    }

    // Run integrity check and extract ring + workout counts.
    let conn = Connection::open_with_flags(staged_db, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .context("opening staged SQLite database")?;
    let integrity: String = conn
        .query_row("PRAGMA quick_check", [], |r| r.get(0))
        .context("running PRAGMA quick_check")?;
    if !integrity.eq_ignore_ascii_case("ok") {
        return Err(anyhow!("SQLite integrity check failed: {integrity}"));
    }

    let event_count = table_row_count(&conn, "events");
    let workout_count = table_row_count(&conn, "personal_workouts");

    // Verify with oura-store too if ring tables exist, and grab serial if available.
    let device_serial = oura_store::storage::Store::open_read_only(staged_db)
        .ok()
        .and_then(|s| s.device_serials().ok())
        .and_then(|list| list.into_iter().next());

    Ok(InspectReport {
        db_bytes: total,
        db_sha256,
        integrity,
        event_count,
        workout_count,
        device_serial,
    })
}

fn table_row_count(conn: &Connection, table: &str) -> i64 {
    let exists: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?1)",
            [table],
            |r| r.get(0),
        )
        .unwrap_or(false);
    if !exists {
        return 0;
    }
    conn.query_row(&format!("SELECT COUNT(*) FROM \"{table}\""), [], |r| r.get(0))
        .unwrap_or(0)
}

fn write_file_atomic_with_budget(
    tmp_path: &Path,
    final_path: &Path,
    data: &[u8],
    available_budget: Option<u64>,
) -> Result<()> {
    if let Some(budget) = available_budget {
        if data.len() as u64 > budget {
            return Err(io::Error::from_raw_os_error(28).into());
        }
    }
    let mut guard = TempFileGuard::new(tmp_path.to_path_buf());
    let mut f = File::create(tmp_path)
        .with_context(|| format!("creating temp file {}", tmp_path.display()))?;
    f.write_all(data)
        .with_context(|| format!("writing temp file {}", tmp_path.display()))?;
    f.sync_all()
        .with_context(|| format!("fsyncing temp file {}", tmp_path.display()))?;
    drop(f);
    fs::rename(tmp_path, final_path).with_context(|| {
        format!(
            "renaming {} -> {}",
            tmp_path.display(),
            final_path.display()
        )
    })?;
    guard.disarm();
    Ok(())
}

fn link_or_copy_atomic(
    existing_target: &Path,
    tmp_path: &Path,
    final_path: &Path,
    fallback_data: &[u8],
) -> Result<()> {
    let _ = fs::remove_file(tmp_path);
    let mut guard = TempFileGuard::new(tmp_path.to_path_buf());
    if fs::hard_link(existing_target, tmp_path).is_ok() {
        fs::rename(tmp_path, final_path).with_context(|| {
            format!(
                "renaming hardlink {} -> {}",
                tmp_path.display(),
                final_path.display()
            )
        })?;
        guard.disarm();
        return Ok(());
    }
    drop(guard);
    write_file_atomic_with_budget(tmp_path, final_path, fallback_data, None)
}

fn is_enospc(err: &anyhow::Error) -> bool {
    err.chain().any(|cause| {
        if let Some(io_err) = cause.downcast_ref::<io::Error>() {
            if io_err.kind() == io::ErrorKind::StorageFull || io_err.raw_os_error() == Some(28) {
                return true;
            }
        }
        if let Some(rusqlite::Error::SqliteFailure(sqlite_err, _)) =
            cause.downcast_ref::<rusqlite::Error>()
        {
            if sqlite_err.code == rusqlite::ErrorCode::DiskFull {
                return true;
            }
        }
        false
    })
}

/// Count unique file bytes inside `dir` (deduplicating hardlinks by inode on Unix so
/// `latest.sqlite.gz` isn't double-counted).
fn unique_bytes_in_dir(dir: &Path) -> u64 {
    #[cfg(unix)]
    {
        use std::collections::HashSet;
        use std::os::unix::fs::MetadataExt;
        let mut seen = HashSet::new();
        let mut total = 0u64;
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                if let Ok(meta) = entry.metadata() {
                    if meta.is_file() && seen.insert((meta.dev(), meta.ino())) {
                        total += meta.len();
                    }
                }
            }
        }
        total
    }
    #[cfg(not(unix))]
    {
        let mut total = 0u64;
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                if let Ok(meta) = entry.metadata() {
                    if meta.is_file() {
                        total += meta.len();
                    }
                }
            }
        }
        total
    }
}
