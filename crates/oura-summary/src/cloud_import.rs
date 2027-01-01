//! Historical Oura Cloud Importer & local sidecar store (`oura_cloud_history.db`).
//!
//! Lets wearers bring years of existing Oura history into open_health without
//! touching the raw BLE event database (`oura.db`). Supports:
//!
//! 1. **Oura Membership Hub export (`.zip` or extracted folder / `.csv` files)** —
//!    the official 2026/2027 export requested via Membership Hub → *Export data* →
//!    *Request your data* (`App Data/*.csv`, semicolon- or comma-delimited, ISO-8601
//!    or epoch-ms timestamps, embedded JSON blobs for HR/HRV/MET/SpO₂).
//! 2. **Legacy Oura Trends CSV** — daily `.csv` exports from Oura on the Web (weekly
//!    and monthly averaged exports are rejected cleanly with a warning).
//! 3. **Oura API v2 JSON** — single-endpoint `{"data": [...]}` / `[...]` dumps or
//!    combined multi-endpoint JSON objects.
//!
//! Precedence invariant: real BLE ring recordings in `oura.db` ALWAYS win over
//! imported cloud history on overlapping dates/hours when `build_summary()` and
//! `hourly_hr` merge the two sources.

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::io::{Cursor, Read, Seek};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use rusqlite::{params, Connection, OpenFlags};
use serde_json::{json, Value};

/// Safety limits when unpacking user-supplied ZIP archives.
const MAX_ZIP_ENTRIES: usize = 2_000;
const MAX_ZIP_ENTRY_BYTES: u64 = 128 * 1024 * 1024; // 128 MiB per file
const MAX_ZIP_TOTAL_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB total uncompressed

const MIN_BPM: f64 = 30.0;
const MAX_BPM: f64 = 240.0;
const MIN_HRV: f64 = 1.0;
const MAX_HRV: f64 = 350.0;

/// Path to the sidecar SQLite database storing imported Oura Cloud history.
pub fn cloud_history_path(db: &Path) -> PathBuf {
    db.parent()
        .unwrap_or(Path::new("."))
        .join("oura_cloud_history.db")
}

/// Imported sleep session loaded from `oura_cloud_history.db` for `build_summary()`.
#[derive(Clone, Debug)]
pub struct CloudSleepRow {
    pub sleep_id: String,
    pub day: String,
    pub sleep_type: String,
    pub bedtime_start_unix: f64,
    pub bedtime_end_unix: f64,
    pub time_in_bed_s: Option<i64>,
    pub total_sleep_s: Option<i64>,
    pub deep_sleep_s: Option<i64>,
    pub light_sleep_s: Option<i64>,
    pub rem_sleep_s: Option<i64>,
    pub awake_s: Option<i64>,
    pub latency_s: Option<i64>,
    pub efficiency: Option<i64>,
    pub average_hrv: Option<f64>,
    pub lowest_hr: Option<f64>,
    pub average_hr: Option<f64>,
    pub average_breath: Option<f64>,
    pub temp_deviation_c: Option<f64>,
    pub stages_5min: Option<Vec<i64>>,
    pub stages_30sec: Option<Vec<i64>>,
    pub hr_series: Vec<(f64, f64)>,
    pub hrv_series: Vec<(f64, f64)>,
    pub sleep_score: Option<i64>,
    pub source_kind: String,
}

/// Imported daily activity row loaded from `oura_cloud_history.db`.
#[derive(Clone, Debug)]
pub struct CloudActivityRow {
    pub day: String,
    pub steps: Option<i64>,
    pub active_calories: Option<f64>,
    pub total_calories: Option<f64>,
    pub equivalent_walking_distance: Option<f64>,
    pub high_activity_s: Option<i64>,
    pub medium_activity_s: Option<i64>,
    pub low_activity_s: Option<i64>,
    pub sedentary_s: Option<i64>,
    pub resting_s: Option<i64>,
    pub non_wear_s: Option<i64>,
    pub activity_score: Option<i64>,
    pub met_profile_96: Option<Vec<f64>>,
    pub source_kind: String,
}

/// Imported daily readiness row.
#[derive(Clone, Debug)]
pub struct CloudReadinessRow {
    pub day: String,
    pub score: Option<i64>,
    pub temperature_deviation: Option<f64>,
    pub temperature_trend_deviation: Option<f64>,
}

/// Imported daily SpO₂ row.
#[derive(Clone, Debug)]
pub struct CloudSpo2Row {
    pub day: String,
    pub spo2_avg: Option<f64>,
    pub breathing_disturbance_index: Option<f64>,
}

/// Imported daily stress row.
#[derive(Clone, Debug)]
pub struct CloudStressRow {
    pub day: String,
    pub stress_high_s: Option<i64>,
    pub recovery_high_s: Option<i64>,
    pub day_summary: Option<String>,
}

/// All imported cloud history loaded in one pass for `build_summary()`.
#[derive(Default, Debug)]
pub struct CloudHistory {
    pub sleeps: Vec<CloudSleepRow>,
    pub activities: BTreeMap<String, CloudActivityRow>,
    pub readiness: BTreeMap<String, CloudReadinessRow>,
    pub spo2: BTreeMap<String, CloudSpo2Row>,
    pub stress: BTreeMap<String, CloudStressRow>,
    pub daily_sleep_scores: BTreeMap<String, i64>,
    pub latest_hr: Option<(f64, f64)>,
}

impl CloudHistory {
    pub fn is_empty(&self) -> bool {
        self.sleeps.is_empty()
            && self.activities.is_empty()
            && self.readiness.is_empty()
            && self.spo2.is_empty()
            && self.stress.is_empty()
            && self.latest_hr.is_none()
    }
}

/// Summary returned after an import completes.
#[derive(Clone, Debug, Default)]
pub struct CloudImportReport {
    pub source_name: String,
    pub formats: Vec<String>,
    pub files_scanned: usize,
    pub files_imported: usize,
    pub sleep_sessions: usize,
    pub activity_days: usize,
    pub readiness_days: usize,
    pub spo2_days: usize,
    pub stress_days: usize,
    pub hr_samples: usize,
    pub profile_updated: bool,
    pub date_start: Option<String>,
    pub date_end: Option<String>,
    pub warnings: Vec<String>,
}

impl CloudImportReport {
    pub fn to_json(&self, status: Value) -> Value {
        json!({
            "ok": true,
            "source_name": self.source_name,
            "formats": self.formats,
            "files_scanned": self.files_scanned,
            "files_imported": self.files_imported,
            "sleep_sessions": self.sleep_sessions,
            "activity_days": self.activity_days,
            "readiness_days": self.readiness_days,
            "spo2_days": self.spo2_days,
            "stress_days": self.stress_days,
            "hr_samples": self.hr_samples,
            "profile_updated": self.profile_updated,
            "date_range": match (&self.date_start, &self.date_end) {
                (Some(s), Some(e)) => json!({ "start": s, "end": e }),
                _ => Value::Null,
            },
            "warnings": self.warnings,
            "status": status,
        })
    }
}

// ── SQLite schema & helpers ───────────────────────────────────────────────────

fn init_schema(conn: &Connection) -> Result<()> {
    conn.execute_batch(
        "PRAGMA journal_mode = WAL;
         PRAGMA synchronous = NORMAL;
         CREATE TABLE IF NOT EXISTS cloud_meta (
             key TEXT PRIMARY KEY,
             value TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_sleep (
             sleep_id TEXT PRIMARY KEY,
             day TEXT NOT NULL,
             sleep_type TEXT NOT NULL,
             bedtime_start_unix REAL NOT NULL,
             bedtime_end_unix REAL NOT NULL,
             time_in_bed_s INTEGER,
             total_sleep_s INTEGER,
             deep_sleep_s INTEGER,
             light_sleep_s INTEGER,
             rem_sleep_s INTEGER,
             awake_s INTEGER,
             latency_s INTEGER,
             efficiency INTEGER,
             average_hrv REAL,
             lowest_hr REAL,
             average_hr REAL,
             average_breath REAL,
             temp_deviation_c REAL,
             stages_5min TEXT,
             stages_30sec TEXT,
             hr_series_json TEXT,
             hrv_series_json TEXT,
             sleep_score INTEGER,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_cloud_sleep_day ON cloud_sleep(day);
         CREATE INDEX IF NOT EXISTS idx_cloud_sleep_end ON cloud_sleep(bedtime_end_unix);
         CREATE TABLE IF NOT EXISTS cloud_activity (
             day TEXT PRIMARY KEY,
             steps INTEGER,
             active_calories REAL,
             total_calories REAL,
             equivalent_walking_distance REAL,
             high_activity_s INTEGER,
             medium_activity_s INTEGER,
             low_activity_s INTEGER,
             sedentary_s INTEGER,
             resting_s INTEGER,
             non_wear_s INTEGER,
             activity_score INTEGER,
             met_profile_96_json TEXT,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_readiness (
             day TEXT PRIMARY KEY,
             score INTEGER,
             temperature_deviation REAL,
             temperature_trend_deviation REAL,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_daily_sleep (
             day TEXT PRIMARY KEY,
             score INTEGER,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_spo2 (
             day TEXT PRIMARY KEY,
             spo2_avg REAL,
             breathing_disturbance_index REAL,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_stress (
             day TEXT PRIMARY KEY,
             stress_high_s INTEGER,
             recovery_high_s INTEGER,
             day_summary TEXT,
             source_kind TEXT NOT NULL,
             imported_unix INTEGER NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cloud_hr (
             unix_s INTEGER PRIMARY KEY,
             bpm REAL NOT NULL,
             source TEXT
         );",
    )
    .context("initializing cloud history schema")?;
    Ok(())
}

fn open_rw(db: &Path) -> Result<Connection> {
    let path = cloud_history_path(db);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("creating directory {}", parent.display()))?;
        }
    }
    let conn = Connection::open(&path)
        .with_context(|| format!("opening cloud history DB {}", path.display()))?;
    init_schema(&conn)?;
    Ok(conn)
}

fn open_ro(db: &Path) -> Option<Connection> {
    let path = cloud_history_path(db);
    if !path.exists() {
        return None;
    }
    Connection::open_with_flags(
        &path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()
}

fn now_unix() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

// ── Public lifecycle API ──────────────────────────────────────────────────────

/// Delete all imported Oura Cloud history next to `db`. Returns `true` if a file existed.
pub fn clear_cloud_history(db: &Path) -> Result<bool> {
    let path = cloud_history_path(db);
    let existed = path.exists();
    for suffix in ["", "-wal", "-shm"] {
        let p = PathBuf::from(format!("{}{}", path.display(), suffix));
        if p.exists() {
            std::fs::remove_file(&p)
                .with_context(|| format!("removing {}", p.display()))?;
        }
    }
    Ok(existed)
}

/// Current status of imported Oura Cloud history (always succeeds; `has_data: false` when absent).
pub fn cloud_import_status(db: &Path) -> Value {
    let empty = || {
        json!({
            "has_data": false,
            "sleep_sessions": 0,
            "activity_days": 0,
            "readiness_days": 0,
            "spo2_days": 0,
            "stress_days": 0,
            "hr_samples": 0,
            "date_range": Value::Null,
            "last_imported_unix": Value::Null,
            "last_source_name": Value::Null,
            "formats": [],
        })
    };
    let Some(conn) = open_ro(db) else {
        return empty();
    };
    let count_of = |table: &str| -> i64 {
        conn.query_row(&format!("SELECT COUNT(*) FROM {table}"), [], |r| r.get(0))
            .unwrap_or(0)
    };
    let sleep_sessions = count_of("cloud_sleep");
    let activity_days = count_of("cloud_activity");
    let readiness_days = count_of("cloud_readiness");
    let spo2_days = count_of("cloud_spo2");
    let stress_days = count_of("cloud_stress");
    let hr_samples = count_of("cloud_hr");
    let has_data = sleep_sessions > 0
        || activity_days > 0
        || readiness_days > 0
        || spo2_days > 0
        || stress_days > 0
        || hr_samples > 0;
    if !has_data {
        return empty();
    }

    let mut min_day: Option<String> = None;
    let mut max_day: Option<String> = None;
    for table in [
        "cloud_sleep",
        "cloud_activity",
        "cloud_readiness",
        "cloud_spo2",
        "cloud_stress",
    ] {
        if let Ok((mn, mx)) = conn.query_row(
            &format!("SELECT MIN(day), MAX(day) FROM {table}"),
            [],
            |r| Ok((r.get::<_, Option<String>>(0)?, r.get::<_, Option<String>>(1)?)),
        ) {
            if let Some(d) = mn {
                if min_day.as_ref().map_or(true, |cur| d < *cur) {
                    min_day = Some(d);
                }
            }
            if let Some(d) = mx {
                if max_day.as_ref().map_or(true, |cur| d > *cur) {
                    max_day = Some(d);
                }
            }
        }
    }

    let meta = |k: &str| -> Option<String> {
        conn.query_row("SELECT value FROM cloud_meta WHERE key = ?1", [k], |r| {
            r.get(0)
        })
        .ok()
    };
    let last_imported_unix = meta("last_imported_unix").and_then(|s| s.parse::<i64>().ok());
    let last_source_name = meta("last_source_name");
    let formats: Value = meta("formats_seen")
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_else(|| json!([]));

    json!({
        "has_data": true,
        "sleep_sessions": sleep_sessions,
        "activity_days": activity_days,
        "readiness_days": readiness_days,
        "spo2_days": spo2_days,
        "stress_days": stress_days,
        "hr_samples": hr_samples,
        "date_range": match (min_day, max_day) {
            (Some(s), Some(e)) => json!({ "start": s, "end": e }),
            _ => Value::Null,
        },
        "last_imported_unix": last_imported_unix,
        "last_source_name": last_source_name,
        "formats": formats,
    })
}

/// Load all imported cloud history for `build_summary()`.
pub fn load_cloud_history(db: &Path) -> CloudHistory {
    let mut out = CloudHistory::default();
    let Some(conn) = open_ro(db) else {
        return out;
    };

    if let Ok(mut stmt) = conn.prepare(
        "SELECT sleep_id, day, sleep_type, bedtime_start_unix, bedtime_end_unix,
                time_in_bed_s, total_sleep_s, deep_sleep_s, light_sleep_s, rem_sleep_s,
                awake_s, latency_s, efficiency, average_hrv, lowest_hr, average_hr,
                average_breath, temp_deviation_c, stages_5min, stages_30sec,
                hr_series_json, hrv_series_json, sleep_score, source_kind
         FROM cloud_sleep
         ORDER BY bedtime_start_unix ASC, bedtime_end_unix ASC",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            let s5: Option<String> = r.get(18)?;
            let s30: Option<String> = r.get(19)?;
            let hr_j: Option<String> = r.get(20)?;
            let hrv_j: Option<String> = r.get(21)?;
            Ok(CloudSleepRow {
                sleep_id: r.get(0)?,
                day: r.get(1)?,
                sleep_type: r.get(2)?,
                bedtime_start_unix: r.get(3)?,
                bedtime_end_unix: r.get(4)?,
                time_in_bed_s: r.get(5)?,
                total_sleep_s: r.get(6)?,
                deep_sleep_s: r.get(7)?,
                light_sleep_s: r.get(8)?,
                rem_sleep_s: r.get(9)?,
                awake_s: r.get(10)?,
                latency_s: r.get(11)?,
                efficiency: r.get(12)?,
                average_hrv: r.get(13)?,
                lowest_hr: r.get(14)?,
                average_hr: r.get(15)?,
                average_breath: r.get(16)?,
                temp_deviation_c: r.get(17)?,
                stages_5min: s5.as_deref().and_then(parse_stage_string),
                stages_30sec: s30.as_deref().and_then(parse_stage_string),
                hr_series: hr_j.as_deref().map(parse_pairs_json).unwrap_or_default(),
                hrv_series: hrv_j.as_deref().map(parse_pairs_json).unwrap_or_default(),
                sleep_score: r.get(22)?,
                source_kind: r.get(23)?,
            })
        }) {
            for row in rows.flatten() {
                out.sleeps.push(row);
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare(
        "SELECT day, steps, active_calories, total_calories, equivalent_walking_distance,
                high_activity_s, medium_activity_s, low_activity_s, sedentary_s, resting_s,
                non_wear_s, activity_score, met_profile_96_json, source_kind
         FROM cloud_activity ORDER BY day ASC",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            let met_j: Option<String> = r.get(12)?;
            let met_profile_96 = met_j
                .as_deref()
                .and_then(|s| serde_json::from_str::<Vec<f64>>(s).ok())
                .filter(|v| v.len() == 96);
            Ok(CloudActivityRow {
                day: r.get(0)?,
                steps: r.get(1)?,
                active_calories: r.get(2)?,
                total_calories: r.get(3)?,
                equivalent_walking_distance: r.get(4)?,
                high_activity_s: r.get(5)?,
                medium_activity_s: r.get(6)?,
                low_activity_s: r.get(7)?,
                sedentary_s: r.get(8)?,
                resting_s: r.get(9)?,
                non_wear_s: r.get(10)?,
                activity_score: r.get(11)?,
                met_profile_96,
                source_kind: r.get(13)?,
            })
        }) {
            for row in rows.flatten() {
                out.activities.insert(row.day.clone(), row);
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare(
        "SELECT day, score, temperature_deviation, temperature_trend_deviation
         FROM cloud_readiness",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok(CloudReadinessRow {
                day: r.get(0)?,
                score: r.get(1)?,
                temperature_deviation: r.get(2)?,
                temperature_trend_deviation: r.get(3)?,
            })
        }) {
            for row in rows.flatten() {
                out.readiness.insert(row.day.clone(), row);
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare("SELECT day, score FROM cloud_daily_sleep") {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, Option<i64>>(1)?))
        }) {
            for (day, score) in rows.flatten() {
                if let Some(sc) = score {
                    out.daily_sleep_scores.insert(day, sc);
                }
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare(
        "SELECT day, spo2_avg, breathing_disturbance_index FROM cloud_spo2",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok(CloudSpo2Row {
                day: r.get(0)?,
                spo2_avg: r.get(1)?,
                breathing_disturbance_index: r.get(2)?,
            })
        }) {
            for row in rows.flatten() {
                out.spo2.insert(row.day.clone(), row);
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare(
        "SELECT day, stress_high_s, recovery_high_s, day_summary FROM cloud_stress",
    ) {
        if let Ok(rows) = stmt.query_map([], |r| {
            Ok(CloudStressRow {
                day: r.get(0)?,
                stress_high_s: r.get(1)?,
                recovery_high_s: r.get(2)?,
                day_summary: r.get(3)?,
            })
        }) {
            for row in rows.flatten() {
                out.stress.insert(row.day.clone(), row);
            }
        }
    }

    if let Ok((u, bpm)) = conn.query_row(
        "SELECT unix_s, bpm FROM cloud_hr ORDER BY unix_s DESC LIMIT 1",
        [],
        |r| Ok((r.get::<_, i64>(0)?, r.get::<_, f64>(1)?)),
    ) {
        if (MIN_BPM..=MAX_BPM).contains(&bpm) {
            out.latest_hr = Some((u as f64, bpm));
        }
    }

    out
}

/// Load imported heart rate samples `(unix_s, bpm)` for `hourly_hr`.
/// If `min_unix` is `Some(t)`, only returns samples at or after `t`.
pub fn load_cloud_hr_samples(db: &Path, min_unix: Option<i64>) -> Vec<(i64, f64)> {
    let Some(conn) = open_ro(db) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let sql = if min_unix.is_some() {
        "SELECT unix_s, bpm FROM cloud_hr WHERE unix_s >= ?1 ORDER BY unix_s ASC"
    } else {
        "SELECT unix_s, bpm FROM cloud_hr ORDER BY unix_s ASC"
    };
    let Ok(mut stmt) = conn.prepare(sql) else {
        return out;
    };
    if let Some(min_u) = min_unix {
        if let Ok(rows) = stmt.query_map([min_u], |r| {
            Ok((r.get::<_, i64>(0)?, r.get::<_, f64>(1)?))
        }) {
            for pair in rows.flatten() {
                if (MIN_BPM..=MAX_BPM).contains(&pair.1) {
                    out.push(pair);
                }
            }
        }
    } else if let Ok(rows) = stmt.query_map([], |r| {
        Ok((r.get::<_, i64>(0)?, r.get::<_, f64>(1)?))
    }) {
        for pair in rows.flatten() {
            if (MIN_BPM..=MAX_BPM).contains(&pair.1) {
                out.push(pair);
            }
        }
    }
    out
}

/// Import an Oura Cloud export from a filesystem path (`.zip`, directory, `.csv`, or `.json`).
pub fn import_oura_cloud_path(db: &Path, import_path: &Path) -> Result<CloudImportReport> {
    if !import_path.exists() {
        return Err(anyhow!("import path not found: {}", import_path.display()));
    }
    let source_name = import_path
        .file_name()
        .map(|s| s.to_string_lossy().into_owned())
        .unwrap_or_else(|| import_path.display().to_string());

    let mut stage = ImportStage::new(source_name);

    if import_path.is_dir() {
        collect_dir_files(import_path, &mut stage)?;
    } else {
        let lower = import_path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let file_bytes = std::fs::read(import_path)
            .with_context(|| format!("reading {}", import_path.display()))?;
        if lower == "zip" || is_zip_magic(&file_bytes) {
            ingest_zip_reader(Cursor::new(&file_bytes), &mut stage)?;
        } else {
            ingest_single_file(&stage.report.source_name.clone(), &file_bytes, &mut stage)?;
        }
    }

    commit_stage(db, stage)
}

/// Import an Oura Cloud export from raw bytes (used by web dashboard file upload).
pub fn import_oura_cloud_bytes(
    db: &Path,
    filename: &str,
    bytes: &[u8],
) -> Result<CloudImportReport> {
    if bytes.is_empty() {
        return Err(anyhow!("uploaded file is empty"));
    }
    let source_name = if filename.trim().is_empty() {
        "oura-export".to_string()
    } else {
        Path::new(filename)
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| filename.to_string())
    };
    let mut stage = ImportStage::new(source_name.clone());
    let lower = source_name.to_ascii_lowercase();
    if lower.ends_with(".zip") || is_zip_magic(bytes) {
        ingest_zip_reader(Cursor::new(bytes), &mut stage)?;
    } else {
        ingest_single_file(&source_name, bytes, &mut stage)?;
    }
    commit_stage(db, stage)
}

// ── Staging accumulator & DB commit ───────────────────────────────────────────

struct ImportStage {
    report: CloudImportReport,
    formats: BTreeSet<String>,
    sleeps: Vec<CloudSleepRow>,
    activities: Vec<CloudActivityRow>,
    readiness: Vec<CloudReadinessRow>,
    daily_sleep: Vec<(String, i64, String)>,
    spo2: Vec<CloudSpo2Row>,
    stress: Vec<CloudStressRow>,
    hr: Vec<(i64, f64, Option<String>)>,
    detected_profile: Option<Value>,
}

impl ImportStage {
    fn new(source_name: String) -> Self {
        Self {
            report: CloudImportReport {
                source_name,
                ..Default::default()
            },
            formats: BTreeSet::new(),
            sleeps: Vec::new(),
            activities: Vec::new(),
            readiness: Vec::new(),
            daily_sleep: Vec::new(),
            spo2: Vec::new(),
            stress: Vec::new(),
            hr: Vec::new(),
            detected_profile: None,
        }
    }

    fn note_day(&mut self, day: &str) {
        if parse_ymd(day).is_none() {
            return;
        }
        if self
            .report
            .date_start
            .as_ref()
            .map_or(true, |cur| day < cur.as_str())
        {
            self.report.date_start = Some(day.to_string());
        }
        if self
            .report
            .date_end
            .as_ref()
            .map_or(true, |cur| day > cur.as_str())
        {
            self.report.date_end = Some(day.to_string());
        }
    }
}

fn commit_stage(db: &Path, mut stage: ImportStage) -> Result<CloudImportReport> {
    let total_records = stage.sleeps.len()
        + stage.activities.len()
        + stage.readiness.len()
        + stage.daily_sleep.len()
        + stage.spo2.len()
        + stage.stress.len()
        + stage.hr.len();

    if total_records == 0 {
        let hint = if !stage.report.warnings.is_empty() {
            format!(" ({})", stage.report.warnings.join("; "))
        } else {
            String::new()
        };
        return Err(anyhow!(
            "No recognizable Oura export records found in {}{hint}. Supported formats: Membership Hub ZIP/CSV, Oura Trends daily CSV, or Oura API v2 JSON.",
            stage.report.source_name
        ));
    }

    let mut conn = open_rw(db)?;
    let imported_unix = now_unix();
    let tx = conn.transaction().context("starting cloud import transaction")?;

    // Track days covered by full sleepmodel/api_v2 so we clear older Trends placeholders.
    let mut full_sleep_days: BTreeSet<String> = BTreeSet::new();
    for s in &stage.sleeps {
        if s.source_kind != "trends_csv" {
            full_sleep_days.insert(s.day.clone());
        }
    }
    if !full_sleep_days.is_empty() {
        let mut del = tx.prepare(
            "DELETE FROM cloud_sleep WHERE day = ?1 AND source_kind = 'trends_csv'",
        )?;
        for day in &full_sleep_days {
            del.execute([day])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_sleep (
                sleep_id, day, sleep_type, bedtime_start_unix, bedtime_end_unix,
                time_in_bed_s, total_sleep_s, deep_sleep_s, light_sleep_s, rem_sleep_s,
                awake_s, latency_s, efficiency, average_hrv, lowest_hr, average_hr,
                average_breath, temp_deviation_c, stages_5min, stages_30sec,
                hr_series_json, hrv_series_json, sleep_score, source_kind, imported_unix
             ) VALUES (
                ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10,
                ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20,
                ?21, ?22, ?23, ?24, ?25
             )
             ON CONFLICT(sleep_id) DO UPDATE SET
                day = excluded.day,
                sleep_type = excluded.sleep_type,
                bedtime_start_unix = excluded.bedtime_start_unix,
                bedtime_end_unix = excluded.bedtime_end_unix,
                time_in_bed_s = COALESCE(excluded.time_in_bed_s, cloud_sleep.time_in_bed_s),
                total_sleep_s = COALESCE(excluded.total_sleep_s, cloud_sleep.total_sleep_s),
                deep_sleep_s = COALESCE(excluded.deep_sleep_s, cloud_sleep.deep_sleep_s),
                light_sleep_s = COALESCE(excluded.light_sleep_s, cloud_sleep.light_sleep_s),
                rem_sleep_s = COALESCE(excluded.rem_sleep_s, cloud_sleep.rem_sleep_s),
                awake_s = COALESCE(excluded.awake_s, cloud_sleep.awake_s),
                latency_s = COALESCE(excluded.latency_s, cloud_sleep.latency_s),
                efficiency = COALESCE(excluded.efficiency, cloud_sleep.efficiency),
                average_hrv = COALESCE(excluded.average_hrv, cloud_sleep.average_hrv),
                lowest_hr = COALESCE(excluded.lowest_hr, cloud_sleep.lowest_hr),
                average_hr = COALESCE(excluded.average_hr, cloud_sleep.average_hr),
                average_breath = COALESCE(excluded.average_breath, cloud_sleep.average_breath),
                temp_deviation_c = COALESCE(excluded.temp_deviation_c, cloud_sleep.temp_deviation_c),
                stages_5min = COALESCE(excluded.stages_5min, cloud_sleep.stages_5min),
                stages_30sec = COALESCE(excluded.stages_30sec, cloud_sleep.stages_30sec),
                hr_series_json = COALESCE(excluded.hr_series_json, cloud_sleep.hr_series_json),
                hrv_series_json = COALESCE(excluded.hrv_series_json, cloud_sleep.hrv_series_json),
                sleep_score = COALESCE(excluded.sleep_score, cloud_sleep.sleep_score),
                source_kind = excluded.source_kind,
                imported_unix = excluded.imported_unix
             WHERE NOT (cloud_sleep.source_kind != 'trends_csv' AND excluded.source_kind = 'trends_csv')",
        )?;
        let mut check_rich = tx.prepare(
            "SELECT 1 FROM cloud_sleep WHERE day = ?1 AND source_kind != 'trends_csv' LIMIT 1",
        )?;
        for s in &stage.sleeps {
            if s.source_kind == "trends_csv"
                && check_rich.exists([&s.day]).unwrap_or(false)
            {
                continue;
            }
            let s5 = s.stages_5min.as_deref().map(encode_stage_string);
            let s30 = s.stages_30sec.as_deref().map(encode_stage_string);
            let hr_j = (!s.hr_series.is_empty()).then(|| encode_pairs_json(&s.hr_series));
            let hrv_j = (!s.hrv_series.is_empty()).then(|| encode_pairs_json(&s.hrv_series));
            stmt.execute(params![
                s.sleep_id,
                s.day,
                s.sleep_type,
                s.bedtime_start_unix,
                s.bedtime_end_unix,
                s.time_in_bed_s,
                s.total_sleep_s,
                s.deep_sleep_s,
                s.light_sleep_s,
                s.rem_sleep_s,
                s.awake_s,
                s.latency_s,
                s.efficiency,
                s.average_hrv,
                s.lowest_hr,
                s.average_hr,
                s.average_breath,
                s.temp_deviation_c,
                s5,
                s30,
                hr_j,
                hrv_j,
                s.sleep_score,
                s.source_kind,
                imported_unix,
            ])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_activity (
                day, steps, active_calories, total_calories, equivalent_walking_distance,
                high_activity_s, medium_activity_s, low_activity_s, sedentary_s, resting_s,
                non_wear_s, activity_score, met_profile_96_json, source_kind, imported_unix
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)
             ON CONFLICT(day) DO UPDATE SET
                steps = COALESCE(excluded.steps, cloud_activity.steps),
                active_calories = COALESCE(excluded.active_calories, cloud_activity.active_calories),
                total_calories = COALESCE(excluded.total_calories, cloud_activity.total_calories),
                equivalent_walking_distance = COALESCE(excluded.equivalent_walking_distance, cloud_activity.equivalent_walking_distance),
                high_activity_s = COALESCE(excluded.high_activity_s, cloud_activity.high_activity_s),
                medium_activity_s = COALESCE(excluded.medium_activity_s, cloud_activity.medium_activity_s),
                low_activity_s = COALESCE(excluded.low_activity_s, cloud_activity.low_activity_s),
                sedentary_s = COALESCE(excluded.sedentary_s, cloud_activity.sedentary_s),
                resting_s = COALESCE(excluded.resting_s, cloud_activity.resting_s),
                non_wear_s = COALESCE(excluded.non_wear_s, cloud_activity.non_wear_s),
                activity_score = COALESCE(excluded.activity_score, cloud_activity.activity_score),
                met_profile_96_json = COALESCE(excluded.met_profile_96_json, cloud_activity.met_profile_96_json),
                source_kind = CASE
                    WHEN cloud_activity.source_kind != 'trends_csv' AND excluded.source_kind = 'trends_csv'
                    THEN cloud_activity.source_kind
                    ELSE excluded.source_kind
                END,
                imported_unix = excluded.imported_unix",
        )?;
        for a in &stage.activities {
            let met_j = a
                .met_profile_96
                .as_ref()
                .and_then(|v| serde_json::to_string(v).ok());
            stmt.execute(params![
                a.day,
                a.steps,
                a.active_calories,
                a.total_calories,
                a.equivalent_walking_distance,
                a.high_activity_s,
                a.medium_activity_s,
                a.low_activity_s,
                a.sedentary_s,
                a.resting_s,
                a.non_wear_s,
                a.activity_score,
                met_j,
                a.source_kind,
                imported_unix,
            ])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_readiness (
                day, score, temperature_deviation, temperature_trend_deviation, source_kind, imported_unix
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(day) DO UPDATE SET
                score = COALESCE(excluded.score, cloud_readiness.score),
                temperature_deviation = COALESCE(excluded.temperature_deviation, cloud_readiness.temperature_deviation),
                temperature_trend_deviation = COALESCE(excluded.temperature_trend_deviation, cloud_readiness.temperature_trend_deviation),
                source_kind = excluded.source_kind,
                imported_unix = excluded.imported_unix",
        )?;
        for r in &stage.readiness {
            stmt.execute(params![
                r.day,
                r.score,
                r.temperature_deviation,
                r.temperature_trend_deviation,
                "cloud",
                imported_unix,
            ])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_daily_sleep (day, score, source_kind, imported_unix)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(day) DO UPDATE SET
                score = COALESCE(excluded.score, cloud_daily_sleep.score),
                source_kind = excluded.source_kind,
                imported_unix = excluded.imported_unix",
        )?;
        for (day, score, kind) in &stage.daily_sleep {
            stmt.execute(params![day, score, kind, imported_unix])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_spo2 (day, spo2_avg, breathing_disturbance_index, source_kind, imported_unix)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(day) DO UPDATE SET
                spo2_avg = COALESCE(excluded.spo2_avg, cloud_spo2.spo2_avg),
                breathing_disturbance_index = COALESCE(excluded.breathing_disturbance_index, cloud_spo2.breathing_disturbance_index),
                source_kind = excluded.source_kind,
                imported_unix = excluded.imported_unix",
        )?;
        for s in &stage.spo2 {
            stmt.execute(params![
                s.day,
                s.spo2_avg,
                s.breathing_disturbance_index,
                "cloud",
                imported_unix,
            ])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT INTO cloud_stress (day, stress_high_s, recovery_high_s, day_summary, source_kind, imported_unix)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(day) DO UPDATE SET
                stress_high_s = COALESCE(excluded.stress_high_s, cloud_stress.stress_high_s),
                recovery_high_s = COALESCE(excluded.recovery_high_s, cloud_stress.recovery_high_s),
                day_summary = COALESCE(excluded.day_summary, cloud_stress.day_summary),
                source_kind = excluded.source_kind,
                imported_unix = excluded.imported_unix",
        )?;
        for st in &stage.stress {
            stmt.execute(params![
                st.day,
                st.stress_high_s,
                st.recovery_high_s,
                st.day_summary,
                "cloud",
                imported_unix,
            ])?;
        }
    }

    {
        let mut stmt = tx.prepare(
            "INSERT OR REPLACE INTO cloud_hr (unix_s, bpm, source) VALUES (?1, ?2, ?3)",
        )?;
        for (unix_s, bpm, src) in &stage.hr {
            stmt.execute(params![unix_s, bpm, src])?;
        }
    }

    // Merge formats_seen with any previous imports.
    let mut all_formats: BTreeSet<String> = tx
        .query_row(
            "SELECT value FROM cloud_meta WHERE key = 'formats_seen'",
            [],
            |r| r.get::<_, String>(0),
        )
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<String>>(&s).ok())
        .unwrap_or_default()
        .into_iter()
        .collect();
    for f in &stage.formats {
        all_formats.insert(f.clone());
    }
    let formats_vec: Vec<String> = all_formats.into_iter().collect();
    let set_meta = |k: &str, v: &str| -> rusqlite::Result<()> {
        tx.execute(
            "INSERT OR REPLACE INTO cloud_meta (key, value) VALUES (?1, ?2)",
            params![k, v],
        )?;
        Ok(())
    };
    set_meta("last_imported_unix", &imported_unix.to_string())?;
    set_meta("last_source_name", &stage.report.source_name)?;
    set_meta("formats_seen", &serde_json::to_string(&formats_vec)?)?;

    tx.commit().context("committing cloud import")?;

    // If the user has not yet created profile.json, prefill it from personalinfo if detected.
    if let Some(prof) = stage.detected_profile.take() {
        let ppath = crate::profile_path(db);
        if !ppath.exists() && crate::write_profile(db, &prof).is_ok() {
            stage.report.profile_updated = true;
        }
    }

    stage.report.formats = stage.formats.into_iter().collect();
    stage.report.sleep_sessions = stage.sleeps.len();
    stage.report.activity_days = stage.activities.len();
    stage.report.readiness_days = stage.readiness.len();
    stage.report.spo2_days = stage.spo2.len();
    stage.report.stress_days = stage.stress.len();
    stage.report.hr_samples = stage.hr.len();
    Ok(stage.report)
}

// ── Archive & Directory Traversal ─────────────────────────────────────────────

fn is_zip_magic(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && bytes[0] == b'P' && bytes[1] == b'K' && (bytes[2] == 3 || bytes[2] == 5)
}

fn should_skip_entry(name: &str) -> bool {
    let norm = name.replace('\\', "/");
    if norm.ends_with('/') {
        return true;
    }
    for seg in norm.split('/') {
        if seg == "__MACOSX" || seg.starts_with("._") || seg == ".DS_Store" {
            return true;
        }
    }
    let lower = norm.to_ascii_lowercase();
    !(lower.ends_with(".csv") || lower.ends_with(".json"))
}

fn collect_dir_files(dir: &Path, stage: &mut ImportStage) -> Result<()> {
    let mut stack = vec![dir.to_path_buf()];
    let mut visited = 0usize;
    while let Some(cur) = stack.pop() {
        let entries = std::fs::read_dir(&cur)
            .with_context(|| format!("reading directory {}", cur.display()))?;
        let mut children: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
        children.sort();
        for p in children {
            if p.is_dir() {
                if p.file_name().and_then(|n| n.to_str()) == Some("__MACOSX") {
                    continue;
                }
                stack.push(p);
            } else {
                visited += 1;
                if visited > MAX_ZIP_ENTRIES {
                    stage.report.warnings.push(format!(
                        "Stopped scanning after {MAX_ZIP_ENTRIES} files"
                    ));
                    return Ok(());
                }
                let name = p.to_string_lossy().into_owned();
                if should_skip_entry(&name) {
                    continue;
                }
                let meta = match std::fs::metadata(&p) {
                    Ok(m) => m,
                    Err(_) => continue,
                };
                if meta.len() > MAX_ZIP_ENTRY_BYTES {
                    stage.report.warnings.push(format!(
                        "Skipped oversized file {} ({} MiB)",
                        p.display(),
                        meta.len() / (1024 * 1024)
                    ));
                    continue;
                }
                if let Ok(bytes) = std::fs::read(&p) {
                    let _ = ingest_single_file(&name, &bytes, stage);
                }
            }
        }
    }
    Ok(())
}

fn ingest_zip_reader<R: Read + Seek>(reader: R, stage: &mut ImportStage) -> Result<()> {
    let mut archive = zip::ZipArchive::new(reader).context("reading ZIP archive")?;
    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(anyhow!(
            "ZIP archive has too many entries ({}, max {MAX_ZIP_ENTRIES})",
            archive.len()
        ));
    }
    let mut total_uncompressed: u64 = 0;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).context("reading ZIP entry")?;
        let name = entry.name().to_string();
        if should_skip_entry(&name) {
            continue;
        }
        if entry.size() > MAX_ZIP_ENTRY_BYTES {
            stage.report.warnings.push(format!(
                "Skipped oversized archive entry {name}"
            ));
            continue;
        }
        let mut buf = Vec::with_capacity(entry.size().min(1024 * 1024) as usize);
        let limited = (&mut entry).take(MAX_ZIP_ENTRY_BYTES + 1);
        let mut limited_reader = limited;
        limited_reader
            .read_to_end(&mut buf)
            .with_context(|| format!("extracting {name}"))?;
        if buf.len() as u64 > MAX_ZIP_ENTRY_BYTES {
            stage.report.warnings.push(format!(
                "Skipped {name}: exceeded {} MiB safety cap",
                MAX_ZIP_ENTRY_BYTES / (1024 * 1024)
            ));
            continue;
        }
        total_uncompressed = total_uncompressed.saturating_add(buf.len() as u64);
        if total_uncompressed > MAX_ZIP_TOTAL_BYTES {
            return Err(anyhow!(
                "ZIP archive exceeded {} MiB uncompressed safety limit",
                MAX_ZIP_TOTAL_BYTES / (1024 * 1024)
            ));
        }
        ingest_single_file(&name, &buf, stage)?;
    }
    Ok(())
}

fn ingest_single_file(name: &str, bytes: &[u8], stage: &mut ImportStage) -> Result<()> {
    stage.report.files_scanned += 1;
    let text = String::from_utf8_lossy(bytes);
    let trimmed = text.trim_start_matches('\u{feff}').trim_start();
    if trimmed.is_empty() {
        return Ok(());
    }
    let lower_name = name.to_ascii_lowercase();
    let looks_json = lower_name.ends_with(".json")
        || trimmed.starts_with('{')
        || trimmed.starts_with('[');
    if looks_json {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            let before = stage_count(stage);
            ingest_json_value(name, &val, stage);
            if stage_count(stage) > before || stage.detected_profile.is_some() {
                stage.report.files_imported += 1;
            }
            return Ok(());
        }
        if lower_name.ends_with(".json") {
            stage
                .report
                .warnings
                .push(format!("Could not parse JSON file {name}"));
            return Ok(());
        }
    }

    let before = stage_count(stage);
    let before_prof = stage.detected_profile.is_some();
    ingest_csv_text(name, trimmed, stage);
    if stage_count(stage) > before || (!before_prof && stage.detected_profile.is_some()) {
        stage.report.files_imported += 1;
    }
    Ok(())
}

fn stage_count(s: &ImportStage) -> usize {
    s.sleeps.len()
        + s.activities.len()
        + s.readiness.len()
        + s.daily_sleep.len()
        + s.spo2.len()
        + s.stress.len()
        + s.hr.len()
}

// ── RFC-4180 CSV parser (auto-detects `;` vs `,`) ─────────────────────────────

fn detect_delimiter(text: &str) -> u8 {
    let mut in_quotes = false;
    let mut semi = 0usize;
    let mut comma = 0usize;
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'"' {
            if in_quotes && i + 1 < bytes.len() && bytes[i + 1] == b'"' {
                i += 2;
                continue;
            }
            in_quotes = !in_quotes;
        } else if !in_quotes {
            if b == b'\n' || b == b'\r' {
                break;
            }
            if b == b';' {
                semi += 1;
            } else if b == b',' {
                comma += 1;
            }
        }
        i += 1;
    }
    if semi > comma {
        b';'
    } else {
        b','
    }
}

fn parse_csv(text: &str) -> Vec<Vec<String>> {
    let delim = detect_delimiter(text);
    let mut rows: Vec<Vec<String>> = Vec::new();
    let mut row: Vec<String> = Vec::new();
    let mut field = String::new();
    let mut in_quotes = false;
    let bytes = text.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let b = bytes[i];
        if in_quotes {
            if b == b'"' {
                if i + 1 < bytes.len() && bytes[i + 1] == b'"' {
                    field.push('"');
                    i += 2;
                } else {
                    in_quotes = false;
                    i += 1;
                }
            } else {
                // Advance UTF-8 char safely.
                let ch = text[i..].chars().next().unwrap();
                field.push(ch);
                i += ch.len_utf8();
            }
        } else if b == b'"' && field.is_empty() {
            in_quotes = true;
            i += 1;
        } else if b == delim {
            row.push(std::mem::take(&mut field));
            i += 1;
        } else if b == b'\r' {
            if i + 1 < bytes.len() && bytes[i + 1] == b'\n' {
                i += 2;
            } else {
                i += 1;
            }
            row.push(std::mem::take(&mut field));
            if row.iter().any(|c| !c.trim().is_empty()) {
                rows.push(std::mem::take(&mut row));
            } else {
                row.clear();
            }
        } else if b == b'\n' {
            i += 1;
            row.push(std::mem::take(&mut field));
            if row.iter().any(|c| !c.trim().is_empty()) {
                rows.push(std::mem::take(&mut row));
            } else {
                row.clear();
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            field.push(ch);
            i += ch.len_utf8();
        }
    }
    if !field.is_empty() || !row.is_empty() {
        row.push(field);
        if row.iter().any(|c| !c.trim().is_empty()) {
            rows.push(row);
        }
    }
    rows
}

fn norm_col(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    let mut last_under = false;
    for ch in name.trim().chars() {
        let lo = ch.to_ascii_lowercase();
        if lo.is_ascii_alphanumeric() {
            out.push(lo);
            last_under = false;
        } else if !last_under && !out.is_empty() {
            out.push('_');
            last_under = true;
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    out
}

struct CsvRow<'a> {
    cols: &'a HashMap<String, usize>,
    cells: &'a [String],
}

impl<'a> CsvRow<'a> {
    fn get(&self, keys: &[&str]) -> Option<&str> {
        for &k in keys {
            if let Some(&idx) = self.cols.get(k) {
                if let Some(val) = self.cells.get(idx) {
                    let t = val.trim();
                    if !t.is_empty()
                        && !t.eq_ignore_ascii_case("null")
                        && !t.eq_ignore_ascii_case("none")
                        && !t.eq_ignore_ascii_case("nan")
                    {
                        return Some(t);
                    }
                }
            }
        }
        None
    }

    fn get_f64(&self, keys: &[&str]) -> Option<f64> {
        let s = self.get(keys)?;
        let cleaned = s.trim_end_matches('%').trim();
        let v: f64 = cleaned.parse().ok()?;
        v.is_finite().then_some(v)
    }

    fn get_i64(&self, keys: &[&str]) -> Option<i64> {
        self.get_f64(keys).map(|v| v.round() as i64)
    }
}

// ── CSV Table Router & Parsers ────────────────────────────────────────────────

fn ingest_csv_text(name: &str, text: &str, stage: &mut ImportStage) {
    let rows = parse_csv(text);
    if rows.len() < 2 {
        return;
    }
    let mut cols: HashMap<String, usize> = HashMap::new();
    for (idx, h) in rows[0].iter().enumerate() {
        let key = norm_col(h);
        if !key.is_empty() {
            cols.entry(key).or_insert(idx);
        }
    }
    let has = |k: &str| cols.contains_key(k);
    let fname = Path::new(name)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(name)
        .to_ascii_lowercase();
    let fname_compact: String = fname.chars().filter(|c| c.is_ascii_alphanumeric()).collect();

    // Reject weekly/monthly averaged Oura Trends exports cleanly.
    if has("week")
        || has("month")
        || (has("date")
            && rows
                .get(1)
                .and_then(|r| cols.get("date").and_then(|&i| r.get(i)))
                .map_or(false, |d| {
                    let t = d.trim();
                    t.contains(" - ") || t.contains("W") || t.len() == 7
                }))
    {
        if has("sleep_score") || has("readiness_score") || has("activity_score") || has("steps") {
            stage.report.warnings.push(format!(
                "Skipped {fname}: weekly/monthly averaged Trends exports are not supported; export Daily Trends or request the Membership Hub ZIP."
            ));
            return;
        }
    }

    // 1. Sleep model (`sleepmodel.csv` / `sleep.csv`)
    let is_trends_combined = (has("sleep_score") || has("readiness_score") || has("activity_score"))
        && (has("steps") || has("active_calorie_burn") || has("average_hrv") || has("resting_heart_rate") || has("lowest_resting_heart_rate"));

    if !is_trends_combined
        && (fname_compact.contains("sleepmodel")
            || (has("bedtime_start")
                && (has("sleep_phase_5_min")
                    || has("sleep_phase_30_sec")
                    || has("deep_sleep_duration")
                    || has("total_sleep_duration")
                    || has("time_in_bed"))))
    {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let Some(sleep) = parse_sleepmodel_csv_row(&r) {
                stage.note_day(&sleep.day);
                stage.sleeps.push(sleep);
            }
        }
        return;
    }

    // 2. Daily activity (`dailyactivity.csv`)
    if !is_trends_combined
        && (fname_compact.contains("dailyactivity")
            || has("equivalent_walking_distance")
            || (has("steps") && (has("active_calories") || has("high_activity_time") || has("met"))))
    {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let Some(act) = parse_dailyactivity_csv_row(&r) {
                stage.note_day(&act.day);
                stage.activities.push(act);
            }
        }
        return;
    }

    // 3. Daily readiness (`dailyreadiness.csv`)
    if !is_trends_combined
        && (fname_compact.contains("dailyreadiness")
            || (has("temperature_deviation") && (has("temperature_trend_deviation") || has("score"))))
    {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let Some(rd) = parse_dailyreadiness_csv_row(&r) {
                stage.note_day(&rd.day);
                stage.readiness.push(rd);
            }
        }
        return;
    }

    // 4. Daily sleep (`dailysleep.csv`)
    if !is_trends_combined
        && (fname_compact.contains("dailysleep")
            || (fname_compact.contains("sleep") && has("score") && has("day") && !has("bedtime_start")))
    {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let (Some(day), Some(score)) = (
                r.get(&["day", "date"]).and_then(normalize_day_str),
                r.get_i64(&["score"]),
            ) {
                stage.note_day(&day);
                stage.daily_sleep.push((day, score, "membership_hub_csv".into()));
            }
        }
        return;
    }

    // 5. Daily SpO2 (`dailyspo2.csv`)
    if fname_compact.contains("spo2")
        || has("spo2_percentage")
        || has("breathing_disturbance_index")
    {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let Some(sp) = parse_dailyspo2_csv_row(&r) {
                stage.note_day(&sp.day);
                stage.spo2.push(sp);
            }
        }
        return;
    }

    // 6. Daily stress (`dailystress.csv`)
    if fname_compact.contains("dailystress") || has("stress_high") || has("recovery_high") {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            if let Some(st) = parse_dailystress_csv_row(&r) {
                stage.note_day(&st.day);
                stage.stress.push(st);
            }
        }
        return;
    }

    // 7. Heart rate (`heartrate.csv`)
    if fname_compact.contains("heartrate") || (has("bpm") && has("timestamp")) {
        stage.formats.insert("membership_hub_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            let Some(ts) = r.get(&["timestamp", "time", "datetime"]).and_then(parse_timestamp_unix) else {
                continue;
            };
            let Some(bpm) = r.get_f64(&["bpm", "heart_rate"]) else {
                continue;
            };
            if !(MIN_BPM..=MAX_BPM).contains(&bpm) {
                continue;
            }
            let src = r.get(&["source"]).map(|s| s.to_string());
            stage.hr.push((ts.round() as i64, bpm, src));
        }
        return;
    }

    // 8. Personal info (`personalinfo.csv`)
    if fname_compact.contains("personalinfo")
        || has("biological_sex")
        || (has("age") && has("weight") && has("height"))
    {
        if let Some(cells) = rows.last() {
            let r = CsvRow { cols: &cols, cells };
            if let Some(prof) = parse_personal_info_fields(
                r.get_f64(&["age"]),
                r.get_f64(&["weight", "weight_kg"]),
                r.get_f64(&["height", "height_m", "height_cm"]),
                r.get(&["biological_sex", "sex"]),
            ) {
                stage.detected_profile = Some(prof);
            }
        }
        return;
    }

    // 9. Legacy Oura Trends CSV (daily multi-metric export)
    if is_trends_combined
        || ((has("date") || has("day"))
            && (has("total_sleep_duration")
                || has("sleep_score")
                || has("average_hrv")
                || has("lowest_resting_heart_rate")
                || has("resting_heart_rate")
                || has("steps")))
    {
        stage.formats.insert("trends_csv".to_string());
        for cells in &rows[1..] {
            let r = CsvRow { cols: &cols, cells };
            parse_trends_csv_row(&r, stage);
        }
    }
}

fn parse_sleepmodel_csv_row(r: &CsvRow<'_>) -> Option<CloudSleepRow> {
    let sleep_type = r
        .get(&["type", "sleep_type"])
        .unwrap_or("long_sleep")
        .to_ascii_lowercase();
    if sleep_type == "deleted" {
        return None;
    }
    let start_unix = r
        .get(&["bedtime_start", "bedtime_start_delta"])
        .and_then(parse_timestamp_unix)?;
    let end_unix = r
        .get(&["bedtime_end", "bedtime_end_delta"])
        .and_then(parse_timestamp_unix)?;
    if end_unix <= start_unix || (end_unix - start_unix) > 24.0 * 3600.0 {
        return None;
    }
    let day = r
        .get(&["day", "summary_date", "date"])
        .and_then(normalize_day_str)
        .unwrap_or_else(|| utc_ymd_from_unix(end_unix));
    let sleep_id = r
        .get(&["id", "sleep_id"])
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("sleep:{day}:{}", start_unix.round() as i64));

    let stages_5min = r
        .get(&["sleep_phase_5_min", "hypnogram_5min"])
        .and_then(parse_stage_string);
    let stages_30sec = r
        .get(&["sleep_phase_30_sec"])
        .and_then(parse_stage_string);

    let hr_series = r
        .get(&["heart_rate", "hr_5min"])
        .map(|s| parse_embedded_series(s, start_unix, 300.0, MIN_BPM, MAX_BPM))
        .unwrap_or_default();
    let hrv_series = r
        .get(&["hrv", "rmssd_5min"])
        .map(|s| parse_embedded_series(s, start_unix, 300.0, MIN_HRV, MAX_HRV))
        .unwrap_or_default();

    let average_hrv = r
        .get_f64(&["average_hrv", "rmssd"])
        .filter(|v| (MIN_HRV..=MAX_HRV).contains(v))
        .or_else(|| mean_series(&hrv_series));
    let lowest_hr = r
        .get_f64(&["lowest_heart_rate", "hr_lowest"])
        .filter(|v| (MIN_BPM..=MAX_BPM).contains(v))
        .or_else(|| min_series(&hr_series));
    let average_hr = r
        .get_f64(&["average_heart_rate", "hr_average"])
        .filter(|v| (MIN_BPM..=MAX_BPM).contains(v))
        .or_else(|| mean_series(&hr_series));
    let average_breath = r
        .get_f64(&["average_breath", "breath_average"])
        .filter(|v| (4.0..=40.0).contains(v));

    let time_in_bed_s = r
        .get_i64(&["time_in_bed", "duration"])
        .or_else(|| Some((end_unix - start_unix).round() as i64));

    Some(CloudSleepRow {
        sleep_id,
        day,
        sleep_type,
        bedtime_start_unix: start_unix,
        bedtime_end_unix: end_unix,
        time_in_bed_s,
        total_sleep_s: r.get_i64(&["total_sleep_duration", "total"]),
        deep_sleep_s: r.get_i64(&["deep_sleep_duration", "deep"]),
        light_sleep_s: r.get_i64(&["light_sleep_duration", "light"]),
        rem_sleep_s: r.get_i64(&["rem_sleep_duration", "rem"]),
        awake_s: r.get_i64(&["awake_time", "awake"]),
        latency_s: r.get_i64(&["latency", "onset_latency"]),
        efficiency: r.get_i64(&["efficiency"]),
        average_hrv,
        lowest_hr,
        average_hr,
        average_breath,
        temp_deviation_c: r.get_f64(&["temperature_delta", "temperature_deviation"]),
        stages_5min,
        stages_30sec,
        hr_series,
        hrv_series,
        sleep_score: r.get_i64(&["score", "sleep_score"]),
        source_kind: "sleepmodel".to_string(),
    })
}

fn parse_dailyactivity_csv_row(r: &CsvRow<'_>) -> Option<CloudActivityRow> {
    let day = r
        .get(&["day", "summary_date", "date"])
        .and_then(normalize_day_str)?;
    let met_profile_96 = r.get(&["met"]).and_then(parse_met_profile_96);
    Some(CloudActivityRow {
        day,
        steps: r.get_i64(&["steps"]),
        active_calories: r.get_f64(&["active_calories", "cal_active"]),
        total_calories: r.get_f64(&["total_calories", "cal_total"]),
        equivalent_walking_distance: r
            .get_f64(&["equivalent_walking_distance", "daily_movement"]),
        high_activity_s: r.get_i64(&["high_activity_time", "high"]),
        medium_activity_s: r.get_i64(&["medium_activity_time", "medium"]),
        low_activity_s: r.get_i64(&["low_activity_time", "low"]),
        sedentary_s: r.get_i64(&["sedentary_time", "inactive"]),
        resting_s: r.get_i64(&["resting_time", "rest"]),
        non_wear_s: r.get_i64(&["non_wear_time", "non_wear"]),
        activity_score: r.get_i64(&["score", "activity_score"]),
        met_profile_96,
        source_kind: "dailyactivity".to_string(),
    })
}

fn parse_dailyreadiness_csv_row(r: &CsvRow<'_>) -> Option<CloudReadinessRow> {
    let day = r
        .get(&["day", "summary_date", "date"])
        .and_then(normalize_day_str)?;
    let score = r.get_i64(&["score", "readiness_score"]);
    let temp_dev = r.get_f64(&["temperature_deviation"]);
    let temp_trend = r.get_f64(&["temperature_trend_deviation"]);
    if score.is_none() && temp_dev.is_none() && temp_trend.is_none() {
        return None;
    }
    Some(CloudReadinessRow {
        day,
        score,
        temperature_deviation: temp_dev,
        temperature_trend_deviation: temp_trend,
    })
}

fn parse_dailyspo2_csv_row(r: &CsvRow<'_>) -> Option<CloudSpo2Row> {
    let day = r
        .get(&["day", "summary_date", "date"])
        .and_then(normalize_day_str)?;
    let spo2_avg = r.get(&["spo2_percentage", "spo2_avg", "average_spo2"]).and_then(|raw| {
        if let Ok(v) = raw.trim_end_matches('%').trim().parse::<f64>() {
            return (70.0..=100.0).contains(&v).then_some(v);
        }
        parse_embedded_json(raw)
            .and_then(|j| j["average"].as_f64())
            .filter(|v| (70.0..=100.0).contains(v))
    });
    let bdi = r.get_f64(&["breathing_disturbance_index"]);
    if spo2_avg.is_none() && bdi.is_none() {
        return None;
    }
    Some(CloudSpo2Row {
        day,
        spo2_avg,
        breathing_disturbance_index: bdi,
    })
}

fn parse_dailystress_csv_row(r: &CsvRow<'_>) -> Option<CloudStressRow> {
    let day = r
        .get(&["day", "summary_date", "date"])
        .and_then(normalize_day_str)?;
    let stress_high_s = r.get_i64(&["stress_high"]);
    let recovery_high_s = r.get_i64(&["recovery_high"]);
    let day_summary = r.get(&["day_summary"]).map(|s| s.to_string());
    if stress_high_s.is_none() && recovery_high_s.is_none() && day_summary.is_none() {
        return None;
    }
    Some(CloudStressRow {
        day,
        stress_high_s,
        recovery_high_s,
        day_summary,
    })
}

fn parse_trends_csv_row(r: &CsvRow<'_>, stage: &mut ImportStage) {
    let Some(day) = r
        .get(&["date", "day", "summary_date"])
        .and_then(normalize_day_str)
    else {
        return;
    };

    // Sleep metrics in Trends CSV (durations are in seconds in Oura Web Trends exports).
    let total_sleep_s = r.get_i64(&["total_sleep_duration", "total_sleep"]);
    let deep_sleep_s = r.get_i64(&["deep_sleep_duration", "deep_sleep"]);
    let light_sleep_s = r.get_i64(&["light_sleep_duration", "light_sleep"]);
    let rem_sleep_s = r.get_i64(&["rem_sleep_duration", "rem_sleep"]);
    let awake_s = r.get_i64(&["awake_time"]);
    let time_in_bed_s = r
        .get_i64(&["total_bedtime", "time_in_bed"])
        .or_else(|| match (total_sleep_s, awake_s) {
            (Some(t), Some(a)) => Some(t + a),
            (Some(t), None) => Some(t),
            _ => None,
        });
    let average_hrv = r
        .get_f64(&["average_hrv", "hrv"])
        .filter(|v| (MIN_HRV..=MAX_HRV).contains(v));
    let lowest_hr = r
        .get_f64(&["lowest_resting_heart_rate", "resting_heart_rate", "lowest_heart_rate"])
        .filter(|v| (MIN_BPM..=MAX_BPM).contains(v));
    let average_hr = r
        .get_f64(&["average_resting_heart_rate", "average_heart_rate"])
        .filter(|v| (MIN_BPM..=MAX_BPM).contains(v));
    let average_breath = r
        .get_f64(&["respiratory_rate", "average_breath"])
        .filter(|v| (4.0..=40.0).contains(v));
    let sleep_score = r.get_i64(&["sleep_score"]);
    let temp_dev = r.get_f64(&["temperature_deviation", "temperature_trend_deviation"]);

    if total_sleep_s.is_some() || average_hrv.is_some() || lowest_hr.is_some() {
        // Use explicit bedtime timestamps if present; otherwise place a representative
        // wake at 07:00 UTC on `day` minus `time_in_bed_s` so the night lands on `day`.
        let (start_unix, end_unix) = match (
            r.get(&["bedtime_start"]).and_then(parse_timestamp_unix),
            r.get(&["bedtime_end"]).and_then(parse_timestamp_unix),
        ) {
            (Some(s), Some(e)) if e > s => (s, e),
            _ => {
                let (y, m, d) = parse_ymd(&day).unwrap();
                let wake = (crate::days_from_civil(y, m, d) * 86_400 + 7 * 3600) as f64;
                let dur = time_in_bed_s.unwrap_or(8 * 3600).clamp(1800, 18 * 3600) as f64;
                (wake - dur, wake)
            }
        };
        stage.note_day(&day);
        stage.sleeps.push(CloudSleepRow {
            sleep_id: format!("trends:{day}"),
            day: day.clone(),
            sleep_type: "long_sleep".to_string(),
            bedtime_start_unix: start_unix,
            bedtime_end_unix: end_unix,
            time_in_bed_s,
            total_sleep_s,
            deep_sleep_s,
            light_sleep_s,
            rem_sleep_s,
            awake_s,
            latency_s: r.get_i64(&["sleep_latency", "latency"]),
            efficiency: r.get_i64(&["sleep_efficiency", "efficiency"]),
            average_hrv,
            lowest_hr,
            average_hr,
            average_breath,
            temp_deviation_c: temp_dev,
            stages_5min: None,
            stages_30sec: None,
            hr_series: Vec::new(),
            hrv_series: Vec::new(),
            sleep_score,
            source_kind: "trends_csv".to_string(),
        });
    }

    let steps = r.get_i64(&["steps"]);
    let active_calories = r.get_f64(&["active_calorie_burn", "active_calories"]);
    let total_calories = r.get_f64(&["total_burn", "total_calories"]);
    let walking_dist = r.get_f64(&["equivalent_walking_distance"]);
    let activity_score = r.get_i64(&["activity_score"]);
    if steps.is_some() || active_calories.is_some() || total_calories.is_some() {
        stage.note_day(&day);
        stage.activities.push(CloudActivityRow {
            day: day.clone(),
            steps,
            active_calories,
            total_calories,
            equivalent_walking_distance: walking_dist,
            high_activity_s: r.get_i64(&["high_activity_time"]),
            medium_activity_s: r.get_i64(&["medium_activity_time"]),
            low_activity_s: r.get_i64(&["low_activity_time"]),
            sedentary_s: r.get_i64(&["inactive_time", "sedentary_time"]),
            resting_s: r.get_i64(&["rest_time", "resting_time"]),
            non_wear_s: r.get_i64(&["non_wear_time"]),
            activity_score,
            met_profile_96: None,
            source_kind: "trends_csv".to_string(),
        });
    }

    let readiness_score = r.get_i64(&["readiness_score"]);
    if readiness_score.is_some() || temp_dev.is_some() {
        stage.note_day(&day);
        stage.readiness.push(CloudReadinessRow {
            day: day.clone(),
            score: readiness_score,
            temperature_deviation: temp_dev,
            temperature_trend_deviation: r.get_f64(&["temperature_trend_deviation"]),
        });
    }

    if let Some(spo2) = r
        .get_f64(&["average_spo2", "spo2_percentage", "blood_oxygen"])
        .filter(|v| (70.0..=100.0).contains(v))
    {
        stage.note_day(&day);
        stage.spo2.push(CloudSpo2Row {
            day,
            spo2_avg: Some(spo2),
            breathing_disturbance_index: r.get_f64(&["breathing_disturbance_index"]),
        });
    }
}

// ── Oura API v2 JSON parser ───────────────────────────────────────────────────

fn ingest_json_value(name: &str, val: &Value, stage: &mut ImportStage) {
    match val {
        Value::Object(map) => {
            // Combined export object (`{ "sleep": [...], "daily_activity": [...], ... }`)
            let mut matched_named = false;
            if let Some(arr) = extract_array_field(map, &["sleep", "sleep_sessions", "sleepmodel"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_sleep_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["daily_activity", "activity"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_activity_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["daily_readiness", "readiness"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_readiness_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["daily_sleep"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_daily_sleep_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["daily_spo2", "spo2"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_spo2_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["daily_stress", "stress"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_stress_array(arr, stage);
                matched_named = true;
            }
            if let Some(arr) = extract_array_field(map, &["heartrate", "heart_rate"]) {
                stage.formats.insert("api_v2_json".to_string());
                ingest_json_hr_array(arr, stage);
                matched_named = true;
            }
            if let Some(pi) = map.get("personal_info").or_else(|| map.get("personalinfo")) {
                if let Some(prof) = parse_personal_info_json(pi) {
                    stage.detected_profile = Some(prof);
                    matched_named = true;
                }
            }
            if !matched_named {
                // Single-endpoint API v2 wrapper `{ "data": [...] }`
                if let Some(arr) = map.get("data").and_then(Value::as_array) {
                    ingest_json_sniffed_array(name, arr, stage);
                } else if map.contains_key("biological_sex")
                    || (map.contains_key("age") && map.contains_key("weight"))
                {
                    if let Some(prof) = parse_personal_info_json(val) {
                        stage.detected_profile = Some(prof);
                    }
                }
            }
        }
        Value::Array(arr) => {
            ingest_json_sniffed_array(name, arr, stage);
        }
        _ => {}
    }
}

fn extract_array_field<'a>(
    map: &'a serde_json::Map<String, Value>,
    keys: &[&str],
) -> Option<&'a [Value]> {
    for &k in keys {
        if let Some(v) = map.get(k) {
            if let Some(arr) = v.as_array() {
                return Some(arr);
            }
            if let Some(arr) = v.get("data").and_then(Value::as_array) {
                return Some(arr);
            }
        }
    }
    None
}

fn ingest_json_sniffed_array(name: &str, arr: &[Value], stage: &mut ImportStage) {
    let Some(first) = arr.iter().find(|v| v.is_object()) else {
        return;
    };
    let lower = name.to_ascii_lowercase();
    stage.formats.insert("api_v2_json".to_string());
    if first.get("bedtime_start").is_some() {
        ingest_json_sleep_array(arr, stage);
    } else if first.get("bpm").is_some() && first.get("timestamp").is_some() {
        ingest_json_hr_array(arr, stage);
    } else if first.get("steps").is_some()
        || first.get("equivalent_walking_distance").is_some()
        || first.get("active_calories").is_some()
    {
        ingest_json_activity_array(arr, stage);
    } else if first.get("spo2_percentage").is_some()
        || first.get("breathing_disturbance_index").is_some()
    {
        ingest_json_spo2_array(arr, stage);
    } else if first.get("stress_high").is_some() || first.get("recovery_high").is_some() {
        ingest_json_stress_array(arr, stage);
    } else if first.get("temperature_deviation").is_some()
        || first.get("temperature_trend_deviation").is_some()
        || lower.contains("readiness")
    {
        ingest_json_readiness_array(arr, stage);
    } else if lower.contains("sleep") && first.get("score").is_some() {
        ingest_json_daily_sleep_array(arr, stage);
    }
}

fn ingest_json_sleep_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let sleep_type = obj
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("long_sleep")
            .to_ascii_lowercase();
        if sleep_type == "deleted" {
            continue;
        }
        let Some(start_unix) = obj.get("bedtime_start").and_then(value_to_timestamp_unix) else {
            continue;
        };
        let Some(end_unix) = obj.get("bedtime_end").and_then(value_to_timestamp_unix) else {
            continue;
        };
        if end_unix <= start_unix || (end_unix - start_unix) > 24.0 * 3600.0 {
            continue;
        }
        let day = obj
            .get("day")
            .or_else(|| obj.get("summary_date"))
            .and_then(Value::as_str)
            .and_then(normalize_day_str)
            .unwrap_or_else(|| utc_ymd_from_unix(end_unix));
        let sleep_id = obj
            .get("id")
            .and_then(Value::as_str)
            .map(|s| s.to_string())
            .unwrap_or_else(|| format!("api_sleep:{day}:{}", start_unix.round() as i64));

        let stages_5min = obj
            .get("sleep_phase_5_min")
            .and_then(Value::as_str)
            .and_then(parse_stage_string);
        let stages_30sec = obj
            .get("sleep_phase_30_sec")
            .and_then(Value::as_str)
            .and_then(parse_stage_string);

        let hr_series = obj
            .get("heart_rate")
            .map(|v| parse_series_value(v, start_unix, 300.0, MIN_BPM, MAX_BPM))
            .unwrap_or_default();
        let hrv_series = obj
            .get("hrv")
            .map(|v| parse_series_value(v, start_unix, 300.0, MIN_HRV, MAX_HRV))
            .unwrap_or_default();

        let average_hrv = obj
            .get("average_hrv")
            .and_then(Value::as_f64)
            .filter(|v| (MIN_HRV..=MAX_HRV).contains(v))
            .or_else(|| mean_series(&hrv_series));
        let lowest_hr = obj
            .get("lowest_heart_rate")
            .and_then(Value::as_f64)
            .filter(|v| (MIN_BPM..=MAX_BPM).contains(v))
            .or_else(|| min_series(&hr_series));
        let average_hr = obj
            .get("average_heart_rate")
            .and_then(Value::as_f64)
            .filter(|v| (MIN_BPM..=MAX_BPM).contains(v))
            .or_else(|| mean_series(&hr_series));
        let average_breath = obj
            .get("average_breath")
            .and_then(Value::as_f64)
            .filter(|v| (4.0..=40.0).contains(v));

        stage.note_day(&day);
        stage.sleeps.push(CloudSleepRow {
            sleep_id,
            day,
            sleep_type,
            bedtime_start_unix: start_unix,
            bedtime_end_unix: end_unix,
            time_in_bed_s: obj
                .get("time_in_bed")
                .and_then(Value::as_i64)
                .or_else(|| Some((end_unix - start_unix).round() as i64)),
            total_sleep_s: obj.get("total_sleep_duration").and_then(Value::as_i64),
            deep_sleep_s: obj.get("deep_sleep_duration").and_then(Value::as_i64),
            light_sleep_s: obj.get("light_sleep_duration").and_then(Value::as_i64),
            rem_sleep_s: obj.get("rem_sleep_duration").and_then(Value::as_i64),
            awake_s: obj.get("awake_time").and_then(Value::as_i64),
            latency_s: obj.get("latency").and_then(Value::as_i64),
            efficiency: obj.get("efficiency").and_then(Value::as_i64),
            average_hrv,
            lowest_hr,
            average_hr,
            average_breath,
            temp_deviation_c: obj
                .get("readiness")
                .and_then(|r| r.get("temperature_deviation"))
                .and_then(Value::as_f64)
                .or_else(|| obj.get("temperature_delta").and_then(Value::as_f64))
                .or_else(|| obj.get("temperature_deviation").and_then(Value::as_f64)),
            stages_5min,
            stages_30sec,
            hr_series,
            hrv_series,
            sleep_score: obj.get("score").and_then(Value::as_i64),
            source_kind: "api_v2".to_string(),
        });
    }
}

fn ingest_json_activity_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(day) = item
            .get("day")
            .or_else(|| item.get("summary_date"))
            .and_then(Value::as_str)
            .and_then(normalize_day_str)
        else {
            continue;
        };
        let met_profile_96 = item.get("met").and_then(parse_met_value_96);
        stage.note_day(&day);
        stage.activities.push(CloudActivityRow {
            day,
            steps: item.get("steps").and_then(Value::as_i64),
            active_calories: item.get("active_calories").and_then(Value::as_f64),
            total_calories: item.get("total_calories").and_then(Value::as_f64),
            equivalent_walking_distance: item
                .get("equivalent_walking_distance")
                .and_then(Value::as_f64),
            high_activity_s: item.get("high_activity_time").and_then(Value::as_i64),
            medium_activity_s: item.get("medium_activity_time").and_then(Value::as_i64),
            low_activity_s: item.get("low_activity_time").and_then(Value::as_i64),
            sedentary_s: item.get("sedentary_time").and_then(Value::as_i64),
            resting_s: item.get("resting_time").and_then(Value::as_i64),
            non_wear_s: item.get("non_wear_time").and_then(Value::as_i64),
            activity_score: item.get("score").and_then(Value::as_i64),
            met_profile_96,
            source_kind: "api_v2".to_string(),
        });
    }
}

fn ingest_json_readiness_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(day) = item
            .get("day")
            .and_then(Value::as_str)
            .and_then(normalize_day_str)
        else {
            continue;
        };
        let score = item.get("score").and_then(Value::as_i64);
        let temp_dev = item.get("temperature_deviation").and_then(Value::as_f64);
        let temp_trend = item
            .get("temperature_trend_deviation")
            .and_then(Value::as_f64);
        if score.is_none() && temp_dev.is_none() && temp_trend.is_none() {
            continue;
        }
        stage.note_day(&day);
        stage.readiness.push(CloudReadinessRow {
            day,
            score,
            temperature_deviation: temp_dev,
            temperature_trend_deviation: temp_trend,
        });
    }
}

fn ingest_json_daily_sleep_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        if let (Some(day), Some(score)) = (
            item.get("day")
                .and_then(Value::as_str)
                .and_then(normalize_day_str),
            item.get("score").and_then(Value::as_i64),
        ) {
            stage.note_day(&day);
            stage.daily_sleep.push((day, score, "api_v2".into()));
        }
    }
}

fn ingest_json_spo2_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(day) = item
            .get("day")
            .and_then(Value::as_str)
            .and_then(normalize_day_str)
        else {
            continue;
        };
        let spo2_avg = item
            .get("spo2_percentage")
            .and_then(|v| v.as_f64().or_else(|| v.get("average").and_then(Value::as_f64)))
            .filter(|v| (70.0..=100.0).contains(v));
        let bdi = item
            .get("breathing_disturbance_index")
            .and_then(Value::as_f64);
        if spo2_avg.is_none() && bdi.is_none() {
            continue;
        }
        stage.note_day(&day);
        stage.spo2.push(CloudSpo2Row {
            day,
            spo2_avg,
            breathing_disturbance_index: bdi,
        });
    }
}

fn ingest_json_stress_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(day) = item
            .get("day")
            .and_then(Value::as_str)
            .and_then(normalize_day_str)
        else {
            continue;
        };
        let stress_high_s = item.get("stress_high").and_then(Value::as_i64);
        let recovery_high_s = item.get("recovery_high").and_then(Value::as_i64);
        let day_summary = item
            .get("day_summary")
            .and_then(Value::as_str)
            .map(|s| s.to_string());
        if stress_high_s.is_none() && recovery_high_s.is_none() && day_summary.is_none() {
            continue;
        }
        stage.note_day(&day);
        stage.stress.push(CloudStressRow {
            day,
            stress_high_s,
            recovery_high_s,
            day_summary,
        });
    }
}

fn ingest_json_hr_array(arr: &[Value], stage: &mut ImportStage) {
    for item in arr {
        let Some(ts) = item.get("timestamp").and_then(value_to_timestamp_unix) else {
            continue;
        };
        let Some(bpm) = item.get("bpm").and_then(Value::as_f64) else {
            continue;
        };
        if !(MIN_BPM..=MAX_BPM).contains(&bpm) {
            continue;
        }
        let src = item
            .get("source")
            .and_then(Value::as_str)
            .map(|s| s.to_string());
        stage.hr.push((ts.round() as i64, bpm, src));
    }
}

// ── Value, Timestamp, Series, and Profile Parsing Helpers ─────────────────────

fn parse_personal_info_json(v: &Value) -> Option<Value> {
    parse_personal_info_fields(
        v.get("age").and_then(Value::as_f64),
        v.get("weight").and_then(Value::as_f64),
        v.get("height").and_then(Value::as_f64),
        v.get("biological_sex")
            .or_else(|| v.get("sex"))
            .and_then(Value::as_str),
    )
}

fn parse_personal_info_fields(
    age: Option<f64>,
    weight: Option<f64>,
    height: Option<f64>,
    sex_str: Option<&str>,
) -> Option<Value> {
    if age.is_none() && weight.is_none() && height.is_none() && sex_str.is_none() {
        return None;
    }
    let mut d = crate::Demographics::default();
    if let Some(a) = age.filter(|a| (10.0..=115.0).contains(a)) {
        d.age = a;
    }
    if let Some(w) = weight.filter(|w| (25.0..=300.0).contains(w)) {
        d.weight_kg = w;
    }
    if let Some(h) = height {
        let hm = if h > 3.0 { h / 100.0 } else { h };
        if (1.0..=2.5).contains(&hm) {
            d.height_m = (hm * 100.0).round() / 100.0;
        }
    }
    if let Some(s) = sex_str {
        let lo = s.trim().to_ascii_lowercase();
        if lo.starts_with('f') {
            d.sex = 'F';
        } else if lo.starts_with('m') {
            d.sex = 'M';
        } else if !lo.is_empty() {
            d.sex = 'O';
        }
    }
    Some(d.to_json())
}

fn parse_embedded_json(raw: &str) -> Option<Value> {
    let t = raw.trim();
    if t.is_empty() {
        return None;
    }
    if let Ok(v) = serde_json::from_str::<Value>(t) {
        return Some(v);
    }
    // Fallback for Python-dict serialization occasionally produced by CSV tools
    // (`{'interval': 300, 'items': [55, None], 'timestamp': '...'}`).
    let converted = t
        .replace("None", "null")
        .replace("True", "true")
        .replace("False", "false")
        .replace('\'', "\"");
    serde_json::from_str::<Value>(&converted).ok()
}

fn parse_embedded_series(
    raw: &str,
    fallback_start: f64,
    default_interval: f64,
    lo: f64,
    hi: f64,
) -> Vec<(f64, f64)> {
    let Some(v) = parse_embedded_json(raw) else {
        return Vec::new();
    };
    parse_series_value(&v, fallback_start, default_interval, lo, hi)
}

fn parse_series_value(
    v: &Value,
    fallback_start: f64,
    default_interval: f64,
    lo: f64,
    hi: f64,
) -> Vec<(f64, f64)> {
    if let Some(arr) = v.as_array() {
        return arr
            .iter()
            .enumerate()
            .filter_map(|(i, x)| {
                let val = x.as_f64()?;
                (lo..=hi)
                    .contains(&val)
                    .then_some((fallback_start + i as f64 * default_interval, val))
            })
            .collect();
    }
    let interval = v
        .get("interval")
        .and_then(Value::as_f64)
        .filter(|x| *x > 0.0)
        .unwrap_or(default_interval);
    let t0 = v
        .get("timestamp")
        .and_then(value_to_timestamp_unix)
        .unwrap_or(fallback_start);
    let Some(items) = v.get("items").and_then(Value::as_array) else {
        return Vec::new();
    };
    items
        .iter()
        .enumerate()
        .filter_map(|(i, x)| {
            let val = x.as_f64()?;
            (lo..=hi)
                .contains(&val)
                .then_some((t0 + i as f64 * interval, val))
        })
        .collect()
}

/// Convert Oura's 1-minute `met` blob (`{"interval": 60, "items": [...], "timestamp": "..."}`)
/// into the 96 × 15-minute `activity_profile` array of `(MET - 1.0).max(0.0)` matching `build_summary`.
fn parse_met_profile_96(raw: &str) -> Option<Vec<f64>> {
    let v = parse_embedded_json(raw)?;
    parse_met_value_96(&v)
}

fn parse_met_value_96(v: &Value) -> Option<Vec<f64>> {
    let interval = v
        .get("interval")
        .and_then(Value::as_f64)
        .filter(|x| *x > 0.0)
        .unwrap_or(60.0);
    let items = v.get("items").and_then(Value::as_array)?;
    if items.is_empty() {
        return None;
    }
    // Determine start minute-of-day in the timestamp's own local offset (Oura activity
    // days begin at 04:00 local time; we wrap cleanly into 0..96 15-min buckets).
    let start_sec_of_day = v
        .get("timestamp")
        .and_then(Value::as_str)
        .and_then(parse_iso_local_sec_of_day)
        .unwrap_or(4 * 3600);
    let mut sum = [0.0f64; 96];
    let mut cnt = [0u32; 96];
    for (i, item) in items.iter().enumerate() {
        let Some(mv) = item.as_f64() else {
            continue;
        };
        if !(0.0..=30.0).contains(&mv) {
            continue;
        }
        let sec = (start_sec_of_day as f64 + i as f64 * interval).rem_euclid(86_400.0);
        let bucket = ((sec / 86_400.0) * 96.0).floor().clamp(0.0, 95.0) as usize;
        sum[bucket] += (mv - 1.0).max(0.0);
        cnt[bucket] += 1;
    }
    if cnt.iter().all(|&c| c == 0) {
        return None;
    }
    Some(
        sum.iter()
            .zip(cnt.iter())
            .map(|(s, c)| {
                if *c > 0 {
                    (s / *c as f64 * 100.0).round() / 100.0
                } else {
                    0.0
                }
            })
            .collect(),
    )
}

fn parse_stage_string(s: &str) -> Option<Vec<i64>> {
    let stages: Vec<i64> = s
        .trim()
        .chars()
        .filter_map(|c| match c {
            '1' => Some(1), // deep
            '2' => Some(2), // light
            '3' => Some(3), // rem
            '4' => Some(4), // awake
            _ => None,
        })
        .collect();
    (!stages.is_empty()).then_some(stages)
}

fn encode_stage_string(stages: &[i64]) -> String {
    stages
        .iter()
        .filter_map(|&c| match c {
            1 => Some('1'),
            2 => Some('2'),
            3 => Some('3'),
            4 => Some('4'),
            _ => None,
        })
        .collect()
}

fn encode_pairs_json(pairs: &[(f64, f64)]) -> String {
    let arr: Vec<[f64; 2]> = pairs
        .iter()
        .map(|&(t, v)| [t.round(), (v * 10.0).round() / 10.0])
        .collect();
    serde_json::to_string(&arr).unwrap_or_else(|_| "[]".into())
}

fn parse_pairs_json(s: &str) -> Vec<(f64, f64)> {
    serde_json::from_str::<Vec<[f64; 2]>>(s)
        .unwrap_or_default()
        .into_iter()
        .map(|p| (p[0], p[1]))
        .collect()
}

fn mean_series(s: &[(f64, f64)]) -> Option<f64> {
    if s.is_empty() {
        return None;
    }
    Some(s.iter().map(|(_, v)| *v).sum::<f64>() / s.len() as f64)
}

fn min_series(s: &[(f64, f64)]) -> Option<f64> {
    s.iter().map(|(_, v)| *v).reduce(f64::min)
}

fn value_to_timestamp_unix(v: &Value) -> Option<f64> {
    if let Some(n) = v.as_f64() {
        return numeric_timestamp_unix(n);
    }
    v.as_str().and_then(parse_timestamp_unix)
}

fn numeric_timestamp_unix(n: f64) -> Option<f64> {
    if !n.is_finite() || n <= 0.0 {
        return None;
    }
    // Epoch milliseconds (e.g. 1740000000000) vs seconds (e.g. 1740000000).
    let s = if n >= 1_000_000_000_000.0 {
        n / 1000.0
    } else {
        n
    };
    // Plausible range: 2000-01-01 .. 2100-01-01
    (946_684_800.0..=4_102_444_800.0).contains(&s).then_some(s)
}

/// Parse ISO-8601 (`2025-04-12T23:14:00-07:00`, `2025-04-12T23:14:00.000Z`,
/// `2025-04-12 23:14:00+0200`) or Unix epoch seconds/milliseconds into UTC unix seconds.
pub fn parse_timestamp_unix(raw: &str) -> Option<f64> {
    let s = raw.trim().trim_matches('"');
    if s.is_empty() {
        return None;
    }
    if let Ok(n) = s.parse::<f64>() {
        return numeric_timestamp_unix(n);
    }
    // Split date and time on 'T' or ' '
    let (date_part, time_rest) = s.split_once('T').or_else(|| s.split_once(' '))?;
    let (y, m, d) = parse_ymd(date_part)?;
    let days = crate::days_from_civil(y, m, d);

    // Split timezone suffix from time_rest
    let (time_part, tz_offset_s) = if let Some(stripped) = time_rest
        .strip_suffix('Z')
        .or_else(|| time_rest.strip_suffix('z'))
    {
        (stripped, 0i64)
    } else if let Some(pos) = time_rest.rfind(['+', '-']) {
        let (tp, off) = time_rest.split_at(pos);
        (tp, parse_tz_offset_s(off)?)
    } else {
        (time_rest, 0i64)
    };

    let mut tp = time_part.split(':');
    let hh: i64 = tp.next()?.parse().ok()?;
    let mm: i64 = tp.next()?.parse().ok()?;
    let sec_str = tp.next().unwrap_or("0");
    let ss: f64 = sec_str.parse().ok()?;
    if !(0..=23).contains(&hh) || !(0..=59).contains(&mm) || !(0.0..61.0).contains(&ss) {
        return None;
    }
    let unix = days as f64 * 86_400.0 + (hh * 3600 + mm * 60 - tz_offset_s) as f64 + ss;
    (946_684_800.0..=4_102_444_800.0)
        .contains(&unix)
        .then_some(unix)
}

fn parse_iso_local_sec_of_day(raw: &str) -> Option<i64> {
    let s = raw.trim();
    let (_, time_rest) = s.split_once('T').or_else(|| s.split_once(' '))?;
    let time_part = if let Some(stripped) = time_rest
        .strip_suffix('Z')
        .or_else(|| time_rest.strip_suffix('z'))
    {
        stripped
    } else if let Some(pos) = time_rest.rfind(['+', '-']) {
        &time_rest[..pos]
    } else {
        time_rest
    };
    let mut tp = time_part.split(':');
    let hh: i64 = tp.next()?.parse().ok()?;
    let mm: i64 = tp.next()?.parse().ok()?;
    let ss: i64 = tp
        .next()
        .and_then(|x| x.split('.').next())
        .and_then(|x| x.parse().ok())
        .unwrap_or(0);
    if !(0..=23).contains(&hh) || !(0..=59).contains(&mm) || !(0..=60).contains(&ss) {
        return None;
    }
    Some(hh * 3600 + mm * 60 + ss)
}

fn parse_tz_offset_s(off: &str) -> Option<i64> {
    let sign = match off.as_bytes().first()? {
        b'+' => 1i64,
        b'-' => -1i64,
        _ => return None,
    };
    let rest = &off[1..];
    let (h, m) = if let Some((hs, ms)) = rest.split_once(':') {
        (hs.parse::<i64>().ok()?, ms.parse::<i64>().ok()?)
    } else if rest.len() == 4 {
        (
            rest[..2].parse::<i64>().ok()?,
            rest[2..4].parse::<i64>().ok()?,
        )
    } else if rest.len() == 2 {
        (rest.parse::<i64>().ok()?, 0i64)
    } else {
        return None;
    };
    if !(0..=23).contains(&h) || !(0..=59).contains(&m) {
        return None;
    }
    Some(sign * (h * 3600 + m * 60))
}

/// Parse `YYYY-MM-DD` (or `YYYY/MM/DD`, or the leading date of an ISO timestamp).
pub fn parse_ymd(raw: &str) -> Option<(i64, u32, u32)> {
    let s = raw.trim();
    let date_only = s
        .split_once('T')
        .or_else(|| s.split_once(' '))
        .map(|(d, _)| d)
        .unwrap_or(s);
    let sep = if date_only.contains('-') {
        '-'
    } else if date_only.contains('/') {
        '/'
    } else {
        return None;
    };
    let mut parts = date_only.split(sep);
    let y: i64 = parts.next()?.parse().ok()?;
    let m: u32 = parts.next()?.parse().ok()?;
    let d: u32 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    if !(2000..=2100).contains(&y) || !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return None;
    }
    Some((y, m, d))
}

fn normalize_day_str(raw: &str) -> Option<String> {
    if let Some((y, m, d)) = parse_ymd(raw) {
        return Some(format!("{y:04}-{m:02}-{d:02}"));
    }
    if let Ok(n) = raw.trim().parse::<f64>() {
        if let Some(u) = numeric_timestamp_unix(n) {
            return Some(utc_ymd_from_unix(u));
        }
    }
    None
}

fn utc_ymd_from_unix(unix_s: f64) -> String {
    let days = (unix_s as i64).div_euclid(86_400);
    let (y, m, d) = crate::civil(days);
    format!("{y:04}-{m:02}-{d:02}")
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "open_health_cloud_import_{label}_{}_{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn build_zip(files: &[(&str, &str)]) -> Vec<u8> {
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut zw = zip::ZipWriter::new(&mut cursor);
            let opts = zip::write::FileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated);
            for (name, body) in files {
                zw.start_file(*name, opts).unwrap();
                zw.write_all(body.as_bytes()).unwrap();
            }
            zw.finish().unwrap();
        }
        cursor.into_inner()
    }

    #[test]
    fn parses_iso_and_epoch_timestamps() {
        let iso = parse_timestamp_unix("2026-03-10T07:00:00-07:00").unwrap();
        let utc = parse_timestamp_unix("2026-03-10T14:00:00Z").unwrap();
        assert!((iso - utc).abs() < 0.001);

        let ms = parse_timestamp_unix(&format!("{}", (utc * 1000.0) as i64)).unwrap();
        assert!((ms - utc).abs() < 0.001);
    }

    #[test]
    fn imports_membership_hub_zip_with_semicolon_csvs_and_embedded_json() {
        let dir = temp_dir("membership_hub");
        let db = dir.join("oura.db");

        // 2026-03-10 23:00 UTC -> 2026-03-11 07:00 UTC (8 hours = 96 × 5-min bins)
        let stages_5m = format!(
            "{}{}{}{}",
            "4".repeat(4),
            "1".repeat(20),
            "2".repeat(52),
            "3".repeat(20)
        );
        let hr_blob = r#"""{"interval": 300, "items": [58, 52, 49, null, 55], "timestamp": "2026-03-10T23:00:00Z"}"""#;
        let hr_csv_cell = format!("\"{}\"", hr_blob.trim_matches('"').replace('"', "\"\""));
        let hrv_blob = r#"{"interval": 300, "items": [50, 68, 75, null, 65], "timestamp": "2026-03-10T23:00:00Z"}"#;
        let hrv_csv_cell = format!("\"{}\"", hrv_blob.replace('"', "\"\""));
        let sleep_csv = format!(
            "\u{feff}id;day;bedtime_start;bedtime_end;type;time_in_bed;total_sleep_duration;deep_sleep_duration;light_sleep_duration;rem_sleep_duration;awake_time;latency;efficiency;average_hrv;lowest_heart_rate;average_heart_rate;average_breath;sleep_phase_5_min;heart_rate;hrv\n\
             s-1;2026-03-11;1773183600000;1773212400000;long_sleep;28800;27600;6000;15600;6000;1200;600;96;64.5;49;54.2;14.5;{stages_5m};{hr_csv_cell};{hrv_csv_cell}\n\
             s-del;2026-03-11;1773183600000;1773212400000;deleted;28800;27600;6000;15600;6000;1200;600;96;64.5;49;54.2;14.5;{stages_5m};;\n"
        );
        let met_items: Vec<String> = (0..120).map(|i| if i < 60 { "1.0".into() } else { "3.5".into() }).collect();
        let met_blob = format!(
            "{{\"interval\": 60, \"items\": [{}], \"timestamp\": \"2026-03-11T04:00:00-07:00\"}}",
            met_items.join(",")
        );
        let met_csv_cell = format!("\"{}\"", met_blob.replace('"', "\"\""));
        let activity_csv = format!(
            "day;steps;active_calories;total_calories;equivalent_walking_distance;high_activity_time;medium_activity_time;low_activity_time;sedentary_time;resting_time;non_wear_time;score;met\n\
             2026-03-11;9850;520;2410;7600;1200;2400;14000;28000;25000;0;88;{met_csv_cell}\n"
        );
        let readiness_csv = "day;score;temperature_deviation;temperature_trend_deviation\n2026-03-11;84;0.12;-0.05\n";
        let spo2_csv = "day;spo2_percentage;breathing_disturbance_index\n2026-03-11;\"{\"\"average\"\": 98.4}\";0\n";
        let stress_csv = "day;stress_high;recovery_high;day_summary\n2026-03-11;3600;7200;restored\n";
        let hr_csv = "timestamp;bpm;source\n2026-03-11T15:00:00Z;62;awake\n2026-03-11T15:05:00Z;65;awake\n";
        let personal_csv = "age;weight;height;biological_sex\n34;72.5;1.80;male\n";

        let zip_bytes = build_zip(&[
            ("__MACOSX/._sleepmodel.csv", "garbage"),
            ("App Data/sleepmodel.csv", &sleep_csv),
            ("App Data/dailyactivity.csv", &activity_csv),
            ("App Data/dailyreadiness.csv", readiness_csv),
            ("App Data/dailyspo2.csv", spo2_csv),
            ("App Data/dailystress.csv", stress_csv),
            ("App Data/heartrate.csv", hr_csv),
            ("App Data/personalinfo.csv", personal_csv),
        ]);

        let report = import_oura_cloud_bytes(&db, "oura_export_2026.zip", &zip_bytes).unwrap();
        assert_eq!(report.sleep_sessions, 1); // deleted row ignored
        assert_eq!(report.activity_days, 1);
        assert_eq!(report.readiness_days, 1);
        assert_eq!(report.spo2_days, 1);
        assert_eq!(report.stress_days, 1);
        assert_eq!(report.hr_samples, 2);
        assert!(report.profile_updated);
        assert_eq!(report.date_start.as_deref(), Some("2026-03-11"));

        let hist = load_cloud_history(&db);
        assert_eq!(hist.sleeps.len(), 1);
        assert_eq!(hist.sleeps[0].stages_5min.as_ref().unwrap().len(), 96);
        assert_eq!(hist.sleeps[0].hr_series.len(), 4);
        assert_eq!(hist.sleeps[0].hrv_series.len(), 4);
        let act = &hist.activities["2026-03-11"];
        assert_eq!(act.steps, Some(9850));
        assert_eq!(act.met_profile_96.as_ref().unwrap().len(), 96);
        // 05:00 local (bucket 20) had MET 3.5 -> (3.5 - 1.0) = 2.5
        assert!((act.met_profile_96.as_ref().unwrap()[20] - 2.5).abs() < 0.01);

        // Idempotent re-import keeps identical counts in status.
        let _ = import_oura_cloud_bytes(&db, "oura_export_2026.zip", &zip_bytes).unwrap();
        let st = cloud_import_status(&db);
        assert_eq!(st["has_data"], true);
        assert_eq!(st["sleep_sessions"], 1);
        assert_eq!(st["hr_samples"], 2);

        // Clear removes everything cleanly.
        assert!(clear_cloud_history(&db).unwrap());
        assert_eq!(cloud_import_status(&db)["has_data"], false);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn trends_csv_imports_and_is_upgraded_by_sleepmodel_not_downgraded() {
        let dir = temp_dir("trends_upgrade");
        let db = dir.join("oura.db");

        let trends = "date,Sleep Score,Total Sleep Duration,Deep Sleep Duration,REM Sleep Duration,Light Sleep Duration,Average HRV,Lowest Resting Heart Rate,Steps,Active Calorie Burn,Readiness Score,Temperature Deviation\n\
                      2026-02-01,82,26400,5400,6000,15000,58,52,8200,410,80,0.05\n";
        let r1 = import_oura_cloud_bytes(&db, "oura_trends.csv", trends.as_bytes()).unwrap();
        assert_eq!(r1.sleep_sessions, 1);
        assert_eq!(r1.activity_days, 1);
        assert_eq!(r1.readiness_days, 1);

        // Upgrading with full API v2 JSON replaces the trends placeholder for 2026-02-01.
        let api_json = json!({
            "sleep": [{
                "id": "v2-feb-01",
                "day": "2026-02-01",
                "type": "long_sleep",
                "bedtime_start": "2026-01-31T23:00:00Z",
                "bedtime_end": "2026-02-01T07:00:00Z",
                "total_sleep_duration": 27000,
                "average_hrv": 61.0,
                "lowest_heart_rate": 50.0,
                "sleep_phase_5_min": "441111222233332222"
            }]
        })
        .to_string();
        let r2 = import_oura_cloud_bytes(&db, "api_v2.json", api_json.as_bytes()).unwrap();
        assert_eq!(r2.sleep_sessions, 1);

        let hist = load_cloud_history(&db);
        assert_eq!(hist.sleeps.len(), 1);
        assert_eq!(hist.sleeps[0].sleep_id, "v2-feb-01");
        assert_eq!(hist.sleeps[0].source_kind, "api_v2");

        // Re-importing trends CSV must NOT overwrite or duplicate the richer api_v2 session.
        let _ = import_oura_cloud_bytes(&db, "oura_trends.csv", trends.as_bytes()).unwrap();
        let hist2 = load_cloud_history(&db);
        assert_eq!(hist2.sleeps.len(), 1);
        assert_eq!(hist2.sleeps[0].sleep_id, "v2-feb-01");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn rejects_weekly_averaged_trends_csv_cleanly() {
        let dir = temp_dir("weekly_reject");
        let db = dir.join("oura.db");
        let weekly = "date,Sleep Score,Steps\n2026-W05,81,9000\n";
        let err = import_oura_cloud_bytes(&db, "weekly.csv", weekly.as_bytes()).unwrap_err();
        assert!(err.to_string().contains("weekly/monthly"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
