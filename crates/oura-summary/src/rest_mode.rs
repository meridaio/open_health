//! Rest / Illness / Travel Mode — persistence and baseline-protection schedule.
//!
//! Stores user-declared rest periods in `rest_mode.json` next to `oura.db` (same
//! sidecar pattern as `profile.json` and `bedtime_overrides.json`):
//! `[{ "id", "start_day", "end_day" (null = ongoing), "reason", "note" }]`.
//!
//! Rest Mode does **not** hide or fabricate measurements: raw nightly HRV, RHR,
//! skin temperature, sleep hours, and daytime stress readings remain visible as
//! recorded. Instead it:
//!
//! 1. **Protects rolling baselines** — Recovery (60-day HRV/RHR/temp), Sleep Need
//!    (90-day personal need), Sleep Score physiology baselines, Symptom Radar
//!    history, and Daytime Stress / Resilience baselines exclude Rest Mode days.
//! 2. **Pauses activity & fitness grading** — on mornings inside a Rest Mode
//!    period, `readiness.rs` marks `activity` and `fitness` as `paused: true` so
//!    a sick, injured, or traveling wearer is not penalized with a low grade for
//!    resting, while `sleep`, `rest`, and `recovery` remain transparent.
//! 3. **Suggests Rest Mode** — when Symptom Radar reports `MINOR_SIGNS` or
//!    `MAJOR_SIGNS` and Rest Mode is not active, `build_summary()` exposes
//!    `suggest_rest_mode: true` with a concise reason.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use crate::{civil, days_from_civil};

pub const VALID_REASONS: &[&str] = &["sick", "injured", "travel", "rest"];
const MAX_NOTE_CHARS: usize = 500;

/// One declared rest / illness / travel period.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RestPeriod {
    pub id: String,
    /// Inclusive local start calendar day (`YYYY-MM-DD`).
    pub start_day: String,
    /// Inclusive local end calendar day (`YYYY-MM-DD`), or `None` while ongoing.
    pub end_day: Option<String>,
    /// One of `"sick" | "injured" | "travel" | "rest"`.
    pub reason: String,
    pub note: Option<String>,
}

impl RestPeriod {
    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "start_day": self.start_day,
            "end_day": self.end_day,
            "reason": self.reason,
            "note": self.note,
        })
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let id = v["id"].as_str()?.trim();
        if id.is_empty() {
            return None;
        }
        let start_day = v["start_day"].as_str()?.trim();
        let start_idx = parse_ymd(start_day)?;
        let end_day = match &v["end_day"] {
            Value::Null => None,
            Value::String(s) if s.trim().is_empty() => None,
            Value::String(s) => {
                let trimmed = s.trim();
                let end_idx = parse_ymd(trimmed)?;
                if end_idx < start_idx {
                    return None;
                }
                Some(trimmed.to_string())
            }
            _ => return None,
        };
        let reason = validate_reason(v["reason"].as_str()?)?.to_string();
        let note = normalize_note(v["note"].as_str());
        Some(Self {
            id: id.to_string(),
            start_day: start_day.to_string(),
            end_day,
            reason,
            note,
        })
    }

    pub fn reason_label(&self) -> &'static str {
        reason_label(&self.reason)
    }

    pub fn covers_day(&self, day_idx: i64) -> bool {
        let Some(start) = parse_ymd(&self.start_day) else {
            return false;
        };
        if day_idx < start {
            return false;
        }
        match self.end_day.as_deref() {
            Some(end_str) => parse_ymd(end_str).is_some_and(|end| day_idx <= end),
            None => true,
        }
    }
}

/// Human-friendly label for a Rest Mode reason code.
pub fn reason_label(reason: &str) -> &'static str {
    match reason {
        "sick" => "Sick",
        "injured" => "Injured",
        "travel" => "Travel",
        "rest" => "Rest",
        _ => "Rest",
    }
}

/// Strictly parse `YYYY-MM-DD` into days since 1970-01-01.
pub fn parse_ymd(s: &str) -> Option<i64> {
    let bytes = s.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    let y: i64 = s[0..4].parse().ok()?;
    let m: u32 = s[5..7].parse().ok()?;
    let d: u32 = s[8..10].parse().ok()?;
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) || !(1970..=9999).contains(&y) {
        return None;
    }
    let idx = days_from_civil(y, m, d);
    // Reject rolled calendar dates like 2026-02-30.
    let (ry, rm, rd) = civil(idx);
    ((ry, rm, rd) == (y, m, d)).then_some(idx)
}

/// Format days since 1970-01-01 as `YYYY-MM-DD`.
pub fn format_day(day_idx: i64) -> String {
    let (y, m, d) = civil(day_idx);
    format!("{y:04}-{m:02}-{d:02}")
}

/// Today's local calendar day index for a UTC offset in hours.
pub fn today_day_idx(tz_hours: f64) -> i64 {
    let now_s = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    (now_s + crate::offset_seconds(tz_hours)).div_euclid(86_400)
}

pub fn validate_reason(raw: &str) -> Option<&'static str> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "sick" => Some("sick"),
        "injured" => Some("injured"),
        "travel" => Some("travel"),
        "rest" => Some("rest"),
        _ => None,
    }
}

fn normalize_note(note: Option<&str>) -> Option<String> {
    let trimmed = note?.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(trimmed.chars().take(MAX_NOTE_CHARS).collect())
}

/// Sidecar JSON path next to `oura.db`.
pub fn rest_mode_path(db: &Path) -> PathBuf {
    db.parent()
        .unwrap_or(Path::new("."))
        .join("rest_mode.json")
}

/// Read persisted rest periods (newest `start_day` first). Returns empty when absent or malformed.
pub fn read_rest_periods(db: &Path) -> Vec<RestPeriod> {
    let Ok(raw) = std::fs::read_to_string(rest_mode_path(db)) else {
        return Vec::new();
    };
    let Ok(val) = serde_json::from_str::<Value>(&raw) else {
        return Vec::new();
    };
    let items = match val {
        Value::Array(arr) => arr,
        Value::Object(map) => match map.get("periods").and_then(Value::as_array) {
            Some(arr) => arr.clone(),
            None => return Vec::new(),
        },
        _ => return Vec::new(),
    };
    let mut periods: Vec<RestPeriod> = items.iter().filter_map(RestPeriod::from_json).collect();
    sort_periods(&mut periods);
    periods
}

fn sort_periods(periods: &mut [RestPeriod]) {
    periods.sort_by(|a, b| {
        b.start_day
            .cmp(&a.start_day)
            .then_with(|| b.end_day.is_none().cmp(&a.end_day.is_none()))
            .then_with(|| b.id.cmp(&a.id))
    });
}

fn write_rest_periods(db: &Path, periods: &[RestPeriod]) -> Result<()> {
    let path = rest_mode_path(db);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("creating directory {}", parent.display()))?;
        }
    }
    let json_arr = Value::Array(periods.iter().map(RestPeriod::to_json).collect());
    let bytes = serde_json::to_vec_pretty(&json_arr)?;
    let tmp = path.with_extension("json.tmp");
    if std::fs::write(&tmp, &bytes).is_ok() {
        std::fs::rename(&tmp, &path).context("replacing rest_mode.json")?;
    } else {
        let _ = std::fs::remove_file(&tmp);
        std::fs::write(&path, &bytes).context("writing rest_mode.json")?;
    }
    Ok(())
}

fn next_id(existing: &[RestPeriod]) -> String {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let base = format!("rest-{ms}");
    if !existing.iter().any(|p| p.id == base) {
        return base;
    }
    let mut n = 1u32;
    loop {
        let cand = format!("{base}-{n}");
        if !existing.iter().any(|p| p.id == cand) {
            return cand;
        }
        n += 1;
    }
}

/// Create a new Rest Mode period (ongoing when `end_day` is `None`).
///
/// If an ongoing period started strictly before `start_day`, it is closed cleanly on
/// `start_day - 1` so ongoing ranges never stack indefinitely. If an ongoing period
/// starts on the exact same `start_day` and the new period is also ongoing, it is
/// updated in place with the new reason and note.
pub fn start_rest_period(
    db: &Path,
    start_day: &str,
    end_day: Option<&str>,
    reason: &str,
    note: Option<&str>,
) -> Result<RestPeriod> {
    let start_day = start_day.trim();
    let start_idx = parse_ymd(start_day)
        .ok_or_else(|| anyhow!("start_day must be a valid YYYY-MM-DD date"))?;
    let end_day_norm = match end_day.map(str::trim).filter(|s| !s.is_empty()) {
        Some(end_s) => {
            let end_idx = parse_ymd(end_s)
                .ok_or_else(|| anyhow!("end_day must be a valid YYYY-MM-DD date"))?;
            if end_idx < start_idx {
                return Err(anyhow!("end_day cannot be before start_day"));
            }
            Some(end_s.to_string())
        }
        None => None,
    };
    let reason_norm = validate_reason(reason)
        .ok_or_else(|| anyhow!("reason must be one of: sick, injured, travel, rest"))?
        .to_string();
    let note_norm = normalize_note(note);

    let mut periods = read_rest_periods(db);

    if end_day_norm.is_none() {
        // Update in place if an ongoing period already starts on this exact day.
        if let Some(existing) = periods
            .iter_mut()
            .find(|p| p.end_day.is_none() && p.start_day == start_day)
        {
            existing.reason = reason_norm;
            existing.note = note_norm;
            let updated = existing.clone();
            sort_periods(&mut periods);
            write_rest_periods(db, &periods)?;
            return Ok(updated);
        }
        // Close earlier ongoing periods on the day before the new period begins.
        for p in &mut periods {
            if p.end_day.is_none() {
                if let Some(p_start) = parse_ymd(&p.start_day) {
                    if p_start < start_idx {
                        p.end_day = Some(format_day(start_idx - 1));
                    } else if p_start > start_idx {
                        // Avoid leaving two overlapping ongoing periods.
                        return Err(anyhow!(
                            "another ongoing rest period starts on {} — end or delete it first",
                            p.start_day
                        ));
                    }
                }
            }
        }
    }

    let period = RestPeriod {
        id: next_id(&periods),
        start_day: start_day.to_string(),
        end_day: end_day_norm,
        reason: reason_norm,
        note: note_norm,
    };
    periods.push(period.clone());
    sort_periods(&mut periods);
    write_rest_periods(db, &periods)?;
    Ok(period)
}

/// End an ongoing (or existing) Rest Mode period by setting its inclusive `end_day`.
/// When `id` is `None` or empty, ends the most recent ongoing period.
pub fn end_rest_period(db: &Path, id: Option<&str>, end_day: &str) -> Result<RestPeriod> {
    let end_day = end_day.trim();
    let end_idx =
        parse_ymd(end_day).ok_or_else(|| anyhow!("end_day must be a valid YYYY-MM-DD date"))?;
    let mut periods = read_rest_periods(db);
    let pos = match id.map(str::trim).filter(|s| !s.is_empty()) {
        Some(target_id) => periods
            .iter()
            .position(|p| p.id == target_id)
            .ok_or_else(|| anyhow!("rest period not found: {target_id}"))?,
        None => periods
            .iter()
            .position(|p| p.end_day.is_none())
            .ok_or_else(|| anyhow!("no ongoing rest period to end"))?,
    };
    let start_idx = parse_ymd(&periods[pos].start_day)
        .ok_or_else(|| anyhow!("stored start_day is invalid"))?;
    if end_idx < start_idx {
        // If user clicks "End today" on a period whose start_day is in the future, reject clearly.
        return Err(anyhow!(
            "end_day ({end_day}) cannot be before start_day ({})",
            periods[pos].start_day
        ));
    }
    periods[pos].end_day = Some(end_day.to_string());
    let updated = periods[pos].clone();
    sort_periods(&mut periods);
    write_rest_periods(db, &periods)?;
    Ok(updated)
}

/// Delete a Rest Mode period by `id`. Returns `true` if a matching period was removed.
pub fn delete_rest_period(db: &Path, id: &str) -> Result<bool> {
    let target = id.trim();
    if target.is_empty() {
        return Err(anyhow!("id is required"));
    }
    let mut periods = read_rest_periods(db);
    let before = periods.len();
    periods.retain(|p| p.id != target);
    let removed = periods.len() < before;
    if removed {
        write_rest_periods(db, &periods)?;
    }
    Ok(removed)
}

/// Fast lookup schedule over declared Rest Mode periods.
#[derive(Clone, Debug, Default)]
pub struct RestSchedule {
    periods: Vec<RestPeriod>,
    ranges: Vec<(i64, Option<i64>, usize)>, // (start_idx, end_idx, index into periods)
}

impl RestSchedule {
    pub fn from_periods(mut periods: Vec<RestPeriod>) -> Self {
        sort_periods(&mut periods);
        let ranges = periods
            .iter()
            .enumerate()
            .filter_map(|(idx, p)| {
                let s = parse_ymd(&p.start_day)?;
                let e = p.end_day.as_deref().and_then(parse_ymd);
                Some((s, e, idx))
            })
            .collect();
        Self { periods, ranges }
    }

    pub fn from_db(db: &Path) -> Self {
        Self::from_periods(read_rest_periods(db))
    }

    pub fn periods(&self) -> &[RestPeriod] {
        &self.periods
    }

    pub fn is_empty(&self) -> bool {
        self.periods.is_empty()
    }

    pub fn is_rest_day(&self, day_idx: i64) -> bool {
        self.ranges
            .iter()
            .any(|&(s, e, _)| day_idx >= s && e.is_none_or(|end| day_idx <= end))
    }

    /// Active period covering `day_idx`, preferring ongoing periods, then newest `start_day`.
    pub fn active_period_on(&self, day_idx: i64) -> Option<&RestPeriod> {
        let mut best: Option<(bool, i64, &RestPeriod)> = None;
        for &(s, e, idx) in &self.ranges {
            if day_idx >= s && e.is_none_or(|end| day_idx <= end) {
                let ongoing = e.is_none();
                let replace = match best {
                    None => true,
                    Some((b_ongoing, b_start, _)) => (ongoing, s) > (b_ongoing, b_start),
                };
                if replace {
                    best = Some((ongoing, s, &self.periods[idx]));
                }
            }
        }
        best.map(|(_, _, p)| p)
    }

    /// Build the `"rest_mode"` JSON payload shared by both web and iOS clients.
    pub fn to_summary_json(
        &self,
        reference_day: i64,
        radar: Option<&Value>,
        excluded_days_count: usize,
    ) -> Value {
        let current = self.active_period_on(reference_day);
        let active = current.is_some();
        let (suggest_rest_mode, suggestion_reason) = if active {
            (false, Value::Null)
        } else {
            radar_suggestion(radar)
        };
        json!({
            "active": active,
            "reference_day": format_day(reference_day),
            "current": current.map(RestPeriod::to_json),
            "history": self.periods.iter().map(RestPeriod::to_json).collect::<Vec<_>>(),
            "suggest_rest_mode": suggest_rest_mode,
            "suggestion_reason": suggestion_reason,
            "excluded_days_count": excluded_days_count,
        })
    }
}

fn radar_suggestion(radar: Option<&Value>) -> (bool, Value) {
    let Some(r) = radar else {
        return (false, Value::Null);
    };
    if r["available"].as_bool() != Some(true) {
        return (false, Value::Null);
    }
    let light = r["traffic_light"]
        .as_str()
        .or_else(|| r["trafficLight"].as_str())
        .unwrap_or("NO_SIGNS");
    let date_suffix = r["date"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(|d| format!(" ({d})"))
        .unwrap_or_default();
    match light {
        "MAJOR_SIGNS" => (
            true,
            json!(format!(
                "Major signs on Symptom Radar{date_suffix} — consider Rest Mode to pause activity penalties and protect your baselines."
            )),
        ),
        "MINOR_SIGNS" => (
            true,
            json!(format!(
                "Minor signs on Symptom Radar{date_suffix} — consider Rest Mode to take an easy day without penalizing your grades."
            )),
        ),
        _ => (false, Value::Null),
    }
}

/// Helper returning the current `"rest_mode"` JSON straight from disk (no DB query).
pub fn status_json(db: &Path, tz_hours: f64) -> Value {
    let schedule = RestSchedule::from_db(db);
    schedule.to_summary_json(today_day_idx(tz_hours), None, 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_db(tag: &str) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!(
            "oura-rest-mode-{tag}-{}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("oura.db");
        (dir, db)
    }

    #[test]
    fn parses_strict_ymd_and_rejects_invalid_dates() {
        assert!(parse_ymd("2026-12-30").is_some());
        assert!(parse_ymd("2024-02-29").is_some());
        assert!(parse_ymd("2026-02-29").is_none());
        assert!(parse_ymd("2026-13-01").is_none());
        assert!(parse_ymd("2026-1-5").is_none());
        assert!(parse_ymd("not-a-date").is_none());
        let d = parse_ymd("2026-09-14").unwrap();
        assert_eq!(format_day(d), "2026-09-14");
    }

    #[test]
    fn persistence_round_trips_start_end_and_delete() {
        let (dir, db) = temp_db("roundtrip");
        assert!(read_rest_periods(&db).is_empty());

        let p1 = start_rest_period(&db, "2026-09-10", None, "sick", Some("  flu  ")).unwrap();
        assert_eq!(p1.reason, "sick");
        assert_eq!(p1.note.as_deref(), Some("flu"));
        assert!(p1.end_day.is_none());

        // Starting a new ongoing period closes the earlier ongoing period on day - 1.
        let p2 = start_rest_period(&db, "2026-09-20", None, "travel", None).unwrap();
        let all = read_rest_periods(&db);
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].id, p2.id);
        assert_eq!(all[1].end_day.as_deref(), Some("2026-09-19"));

        // End p2 cleanly.
        let ended = end_rest_period(&db, Some(&p2.id), "2026-09-24").unwrap();
        assert_eq!(ended.end_day.as_deref(), Some("2026-09-24"));

        // Ending before start_day fails.
        assert!(end_rest_period(&db, Some(&p2.id), "2026-09-18").is_err());

        // Schedule day membership is inclusive on both ends.
        let sched = RestSchedule::from_db(&db);
        assert!(!sched.is_rest_day(parse_ymd("2026-09-09").unwrap()));
        assert!(sched.is_rest_day(parse_ymd("2026-09-10").unwrap()));
        assert!(sched.is_rest_day(parse_ymd("2026-09-19").unwrap()));
        assert!(sched.is_rest_day(parse_ymd("2026-09-20").unwrap()));
        assert!(sched.is_rest_day(parse_ymd("2026-09-24").unwrap()));
        assert!(!sched.is_rest_day(parse_ymd("2026-09-25").unwrap()));

        // Delete removes matching entry only.
        assert!(delete_rest_period(&db, &p1.id).unwrap());
        assert!(!delete_rest_period(&db, "nonexistent").unwrap());
        assert_eq!(read_rest_periods(&db).len(), 1);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn suggests_rest_mode_only_when_radar_flags_signs_and_inactive() {
        let minor = json!({ "available": true, "trafficLight": "MINOR_SIGNS", "date": "2026-12-30" });
        let major = json!({ "available": true, "traffic_light": "MAJOR_SIGNS", "date": "2026-12-30" });
        let clear = json!({ "available": true, "trafficLight": "NO_SIGNS", "date": "2026-12-30" });

        let empty = RestSchedule::default();
        let ref_day = parse_ymd("2026-12-30").unwrap();

        let s_clear = empty.to_summary_json(ref_day, Some(&clear), 0);
        assert_eq!(s_clear["suggest_rest_mode"], false);
        assert!(s_clear["suggestion_reason"].is_null());

        let s_minor = empty.to_summary_json(ref_day, Some(&minor), 0);
        assert_eq!(s_minor["suggest_rest_mode"], true);
        assert!(s_minor["suggestion_reason"].as_str().unwrap().contains("Minor signs"));

        let s_major = empty.to_summary_json(ref_day, Some(&major), 0);
        assert_eq!(s_major["suggest_rest_mode"], true);
        assert!(s_major["suggestion_reason"].as_str().unwrap().contains("Major signs"));

        // Active Rest Mode suppresses the suggestion.
        let active_sched = RestSchedule::from_periods(vec![RestPeriod {
            id: "r1".into(),
            start_day: "2026-12-29".into(),
            end_day: None,
            reason: "sick".into(),
            note: None,
        }]);
        let s_active = active_sched.to_summary_json(ref_day, Some(&major), 1);
        assert_eq!(s_active["active"], true);
        assert_eq!(s_active["suggest_rest_mode"], false);
        assert!(s_active["suggestion_reason"].is_null());
    }
}
