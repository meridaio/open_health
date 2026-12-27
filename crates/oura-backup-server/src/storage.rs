use std::fs::{self, File};
use std::io::{Read, Write};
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
        Ok(Self {
            data_dir,
            subdir,
            retain: retain.max(1),
            write_lock: Mutex::new(()),
        })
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

        // Decompress into staging & verify SQLite integrity before acquiring the manifest lock.
        let staged_db = self
            .staging_dir()
            .join(format!("verify-{created_unix}-{nonce}-{short_sha}.sqlite"));
        let report = decompress_and_verify(
            gzip_bytes,
            &staged_db,
            headers.expected_db_sha256.as_deref(),
        );
        let _ = fs::remove_file(&staged_db);
        let report = report?;

        let _guard = self.write_lock.lock().expect("write lock poisoned");

        // Build unique snapshot ID (timestamp + short hash; append suffix if same second + hash).
        let base_id = format!("{created_unix}-{short_sha}");
        let mut manifest = self.load_manifest_unlocked()?;
        let id = if manifest.snapshots.iter().any(|s| s.id == base_id) {
            format!("{base_id}-{nonce}")
        } else {
            base_id
        };
        let filename = format!("{id}.sqlite.gz");
        let final_path = self.snapshots_dir().join(&filename);
        let tmp_gz = self.staging_dir().join(format!("{filename}.tmp"));

        write_file_atomic(&tmp_gz, &final_path, gzip_bytes)?;

        // Update latest.sqlite.gz atomically as well for easy CLI/ZFS inspection.
        let latest_tmp = self.staging_dir().join("latest.sqlite.gz.tmp");
        let latest_path = self.snapshots_dir().join("latest.sqlite.gz");
        write_file_atomic(&latest_tmp, &latest_path, gzip_bytes)?;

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

        // Enforce retention count.
        while manifest.snapshots.len() > self.retain {
            if let Some(old) = manifest.snapshots.pop() {
                let old_path = self.snapshots_dir().join(&old.filename);
                let _ = fs::remove_file(old_path);
            }
        }

        self.save_manifest_unlocked(&manifest)?;
        Ok(meta)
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
        write_file_atomic(&tmp, &dest, body)?;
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
        write_file_atomic(&tmp, &self.manifest_path(), &bytes)
    }
}

/// Inspect a `.sqlite.gz` backup file on disk (used by CLI `inspect` subcommand).
pub fn inspect_gzip_backup(path: &Path) -> Result<InspectReport> {
    let gzip_bytes = fs::read(path).with_context(|| format!("reading {}", path.display()))?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let staged = std::env::temp_dir().join(format!("oura-inspect-{now}.sqlite"));
    let report = decompress_and_verify(&gzip_bytes, &staged, None);
    let _ = fs::remove_file(&staged);
    report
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

fn write_file_atomic(tmp_path: &Path, final_path: &Path, data: &[u8]) -> Result<()> {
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
    Ok(())
}
