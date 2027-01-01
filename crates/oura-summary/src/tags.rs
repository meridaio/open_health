//! Local-first Tags, Daily Journal, and Transparent N-of-1 Impact Analytics.
//!
//! Entries, daily notes, and self-experiments live in `tags_journal.json` beside
//! `oura.db` (same sidecar convention as `bedtime_overrides.json` and `profile.json`),
//! so both the web dashboard and the native iOS app share the exact same format and
//! statistical calculations without requiring SQLite schema migrations.
//!
//! ## Statistical transparency
//! - Evening / daytime tags logged on calendar day `D` are aligned to the **following
//!   night** (`D + 1` wake date) for sleep and morning recovery metrics, and to the
//!   **same day** (`D`) for daytime stress.
//! - Untagged comparison observations are restricted to `±60` days around each tag's
//!   observed dates to reduce seasonal confounding.
//! - Every metric reports sample counts (`n`, `baseline_n`), `mean_delta`, `median_delta`,
//!   two-sided Welch's t-test `p_value`, pooled `cohens_d`, and a sample-size-gated
//!   confidence tier (`insufficient` / `low` / `medium` / `high`).

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use crate::{civil, days_from_civil, mean, median_of};

pub const MIN_IMPACT_SAMPLES: usize = 3;
pub const BASELINE_WINDOW_DAYS: i64 = 60;
pub const DEFAULT_EXPERIMENT_BASELINE_DAYS: u32 = 14;
const JOURNAL_VERSION: u32 = 1;
const MAX_TAG_SLUG_LEN: usize = 48;
const MAX_NOTE_LEN: usize = 1000;
const MAX_NAME_LEN: usize = 120;
const MAX_EXPERIMENT_DAYS: i64 = 180;

static ID_SEQ: AtomicU64 = AtomicU64::new(1);

pub struct PresetTag {
    pub slug: &'static str,
    pub label: &'static str,
}

pub const PRESET_TAGS: &[PresetTag] = &[
    PresetTag {
        slug: "late_meal",
        label: "Late meal",
    },
    PresetTag {
        slug: "alcohol",
        label: "Alcohol",
    },
    PresetTag {
        slug: "caffeine_late",
        label: "Late caffeine",
    },
    PresetTag {
        slug: "sauna",
        label: "Sauna",
    },
    PresetTag {
        slug: "magnesium",
        label: "Magnesium",
    },
    PresetTag {
        slug: "travel",
        label: "Travel",
    },
    PresetTag {
        slug: "hard_workout",
        label: "Hard workout",
    },
    PresetTag {
        slug: "stressful_day",
        label: "Stressful day",
    },
    PresetTag {
        slug: "cold_plunge",
        label: "Cold plunge",
    },
    PresetTag {
        slug: "sick",
        label: "Sick",
    },
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TagEntry {
    pub id: String,
    pub day: String,
    pub timestamp_unix: Option<i64>,
    pub tag: String,
    pub label: String,
    pub note: Option<String>,
}

impl TagEntry {
    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "day": self.day,
            "timestamp_unix": self.timestamp_unix,
            "tag": self.tag,
            "label": self.label,
            "note": self.note,
        })
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let id = v["id"].as_str()?.trim();
        let day = v["day"].as_str()?.trim();
        if id.is_empty() || parse_ymd(day).is_err() {
            return None;
        }
        let raw_tag = v["tag"].as_str()?;
        let tag = normalize_tag_slug(raw_tag).ok()?;
        let label = display_label_for_tag(&tag, v["label"].as_str());
        let timestamp_unix = v["timestamp_unix"].as_i64().filter(|&t| t > 0);
        let note = v["note"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(MAX_NOTE_LEN).collect());
        Some(Self {
            id: id.to_string(),
            day: day.to_string(),
            timestamp_unix,
            tag,
            label,
            note,
        })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Experiment {
    pub id: String,
    pub name: String,
    pub tag: String,
    pub start_day: String,
    pub end_day: String,
    pub baseline_days: u32,
    pub note: Option<String>,
}

impl Experiment {
    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "name": self.name,
            "tag": self.tag,
            "start_day": self.start_day,
            "end_day": self.end_day,
            "baseline_days": self.baseline_days,
            "note": self.note,
        })
    }

    pub fn from_json(v: &Value) -> Option<Self> {
        let id = v["id"].as_str()?.trim();
        let name = v["name"].as_str()?.trim();
        let start_day = v["start_day"].as_str()?.trim();
        let end_day = v["end_day"].as_str()?.trim();
        let start = parse_ymd(start_day).ok()?;
        let end = parse_ymd(end_day).ok()?;
        if id.is_empty() || name.is_empty() || end < start {
            return None;
        }
        let tag = normalize_tag_slug(v["tag"].as_str()?).ok()?;
        let baseline_days = v["baseline_days"]
            .as_u64()
            .unwrap_or(DEFAULT_EXPERIMENT_BASELINE_DAYS as u64)
            .clamp(7, 60) as u32;
        let note = v["note"]
            .as_str()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.chars().take(MAX_NOTE_LEN).collect());
        Some(Self {
            id: id.to_string(),
            name: name.chars().take(MAX_NAME_LEN).collect(),
            tag,
            start_day: start_day.to_string(),
            end_day: end_day.to_string(),
            baseline_days,
            note,
        })
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TagsJournal {
    pub entries: Vec<TagEntry>,
    pub notes: BTreeMap<String, String>,
    pub experiments: Vec<Experiment>,
}

impl TagsJournal {
    pub fn to_json(&self) -> Value {
        json!({
            "version": JOURNAL_VERSION,
            "entries": self.entries.iter().map(TagEntry::to_json).collect::<Vec<_>>(),
            "notes": self.notes,
            "experiments": self.experiments.iter().map(Experiment::to_json).collect::<Vec<_>>(),
        })
    }

    pub fn from_json(v: &Value) -> Self {
        let entries = v["entries"]
            .as_array()
            .map(|arr| arr.iter().filter_map(TagEntry::from_json).collect())
            .unwrap_or_default();
        let notes = v["notes"]
            .as_object()
            .map(|obj| {
                obj.iter()
                    .filter_map(|(k, val)| {
                        if parse_ymd(k).is_err() {
                            return None;
                        }
                        let text = val.as_str()?.trim();
                        (!text.is_empty())
                            .then(|| (k.clone(), text.chars().take(MAX_NOTE_LEN).collect()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let experiments = v["experiments"]
            .as_array()
            .map(|arr| arr.iter().filter_map(Experiment::from_json).collect())
            .unwrap_or_default();
        Self {
            entries,
            notes,
            experiments,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct DayMetrics {
    pub sleep_score: Option<f64>,
    pub deep_pct: Option<f64>,
    pub rem_pct: Option<f64>,
    pub efficiency_pct: Option<f64>,
    pub hrv_ms: Option<f64>,
    pub rhr_bpm: Option<f64>,
    pub skin_temp_c: Option<f64>,
    pub readiness_score: Option<f64>,
    pub daytime_stress_min: Option<f64>,
}

// ── persistence ───────────────────────────────────────────────────────────────

pub fn tags_journal_path(db: &Path) -> PathBuf {
    db.parent()
        .unwrap_or(Path::new("."))
        .join("tags_journal.json")
}

pub fn read_tags_journal(db: &Path) -> TagsJournal {
    std::fs::read_to_string(tags_journal_path(db))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .map(|v| TagsJournal::from_json(&v))
        .unwrap_or_default()
}

pub fn write_tags_journal(db: &Path, journal: &TagsJournal) -> Result<()> {
    let path = tags_journal_path(db);
    let parent = path.parent().unwrap_or(Path::new("."));
    if !parent.as_os_str().is_empty() && !parent.exists() {
        std::fs::create_dir_all(parent).context("creating journal directory")?;
    }
    let tmp = parent.join(format!(
        ".tags_journal.json.tmp.{}.{}",
        std::process::id(),
        ID_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let bytes = serde_json::to_vec_pretty(&journal.to_json())?;
    std::fs::write(&tmp, bytes).context("writing temporary tags_journal.json")?;
    std::fs::rename(&tmp, &path).with_context(|| {
        let _ = std::fs::remove_file(&tmp);
        "replacing tags_journal.json"
    })?;
    Ok(())
}

pub fn add_tag_entry(
    db: &Path,
    day: &str,
    raw_tag: &str,
    note: Option<&str>,
    timestamp_unix: Option<i64>,
) -> Result<TagEntry> {
    let day = day.trim();
    parse_ymd(day)?;
    let tag = normalize_tag_slug(raw_tag)?;
    let label = display_label_for_tag(&tag, Some(raw_tag));
    let clean_note = clean_optional_note(note)?;
    let entry = TagEntry {
        id: new_id("t"),
        day: day.to_string(),
        timestamp_unix: timestamp_unix.filter(|&t| t > 0),
        tag,
        label,
        note: clean_note,
    };
    let mut journal = read_tags_journal(db);
    journal.entries.push(entry.clone());
    journal.entries.sort_by(|a, b| {
        a.day
            .cmp(&b.day)
            .then_with(|| a.timestamp_unix.cmp(&b.timestamp_unix))
            .then_with(|| a.id.cmp(&b.id))
    });
    write_tags_journal(db, &journal)?;
    Ok(entry)
}

pub fn delete_tag_entry(db: &Path, id: &str) -> Result<bool> {
    let id = id.trim();
    if id.is_empty() {
        return Err(anyhow!("tag entry id is required"));
    }
    let mut journal = read_tags_journal(db);
    let before = journal.entries.len();
    journal.entries.retain(|e| e.id != id);
    let removed = journal.entries.len() != before;
    if removed {
        write_tags_journal(db, &journal)?;
    }
    Ok(removed)
}

pub fn save_daily_note(db: &Path, day: &str, note: &str) -> Result<()> {
    let day = day.trim();
    parse_ymd(day)?;
    let trimmed = note.trim();
    if trimmed.chars().count() > MAX_NOTE_LEN {
        return Err(anyhow!("note must be {MAX_NOTE_LEN} characters or fewer"));
    }
    let mut journal = read_tags_journal(db);
    if trimmed.is_empty() {
        journal.notes.remove(day);
    } else {
        journal.notes.insert(day.to_string(), trimmed.to_string());
    }
    write_tags_journal(db, &journal)?;
    Ok(())
}

pub fn create_experiment(
    db: &Path,
    name: &str,
    raw_tag: &str,
    start_day: &str,
    end_day: &str,
    baseline_days: u32,
    note: Option<&str>,
) -> Result<Experiment> {
    let name = name.trim();
    if name.is_empty() {
        return Err(anyhow!("experiment name is required"));
    }
    if name.chars().count() > MAX_NAME_LEN {
        return Err(anyhow!(
            "experiment name must be {MAX_NAME_LEN} characters or fewer"
        ));
    }
    let tag = normalize_tag_slug(raw_tag)?;
    let start_day = start_day.trim();
    let end_day = end_day.trim();
    let start = parse_ymd(start_day)?;
    let end = parse_ymd(end_day)?;
    if end < start {
        return Err(anyhow!("end_day must be on or after start_day"));
    }
    if end - start + 1 > MAX_EXPERIMENT_DAYS {
        return Err(anyhow!(
            "experiment duration must be {MAX_EXPERIMENT_DAYS} days or fewer"
        ));
    }
    let baseline_days = baseline_days.clamp(7, 60);
    let clean_note = clean_optional_note(note)?;
    let exp = Experiment {
        id: new_id("e"),
        name: name.to_string(),
        tag,
        start_day: start_day.to_string(),
        end_day: end_day.to_string(),
        baseline_days,
        note: clean_note,
    };
    let mut journal = read_tags_journal(db);
    journal.experiments.push(exp.clone());
    journal
        .experiments
        .sort_by(|a, b| b.start_day.cmp(&a.start_day).then_with(|| a.id.cmp(&b.id)));
    write_tags_journal(db, &journal)?;
    Ok(exp)
}

pub fn delete_experiment(db: &Path, id: &str) -> Result<bool> {
    let id = id.trim();
    if id.is_empty() {
        return Err(anyhow!("experiment id is required"));
    }
    let mut journal = read_tags_journal(db);
    let before = journal.experiments.len();
    journal.experiments.retain(|e| e.id != id);
    let removed = journal.experiments.len() != before;
    if removed {
        write_tags_journal(db, &journal)?;
    }
    Ok(removed)
}

// ── normalization & date helpers ──────────────────────────────────────────────

pub fn normalize_tag_slug(raw: &str) -> Result<String> {
    let mut out = String::new();
    let mut prev_underscore = false;
    for ch in raw.trim().chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
            prev_underscore = false;
        } else if !out.is_empty() && !prev_underscore {
            out.push('_');
            prev_underscore = true;
        }
    }
    while out.ends_with('_') {
        out.pop();
    }
    if out.is_empty() {
        return Err(anyhow!("tag must contain at least one letter or digit"));
    }
    if out.len() > MAX_TAG_SLUG_LEN {
        return Err(anyhow!("tag must be {MAX_TAG_SLUG_LEN} characters or fewer"));
    }
    Ok(out)
}

pub fn display_label_for_tag(slug: &str, raw: Option<&str>) -> String {
    if let Some(preset) = PRESET_TAGS.iter().find(|p| p.slug == slug) {
        return preset.label.to_string();
    }
    let candidate = raw
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.contains('_'))
        .map(str::to_string)
        .unwrap_or_else(|| slug.replace('_', " "));
    let mut chars = candidate.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
        None => slug.to_string(),
    }
}

pub fn parse_ymd(s: &str) -> Result<i64> {
    let bytes = s.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return Err(anyhow!("date must be formatted YYYY-MM-DD: {s:?}"));
    }
    let y: i64 = s[0..4]
        .parse()
        .map_err(|_| anyhow!("invalid year in {s:?}"))?;
    let m: u32 = s[5..7]
        .parse()
        .map_err(|_| anyhow!("invalid month in {s:?}"))?;
    let d: u32 = s[8..10]
        .parse()
        .map_err(|_| anyhow!("invalid day in {s:?}"))?;
    if !(1970..=2100).contains(&y) || !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return Err(anyhow!("date out of range: {s:?}"));
    }
    let days = days_from_civil(y, m, d);
    if civil(days) != (y, m, d) {
        return Err(anyhow!("invalid calendar date: {s:?}"));
    }
    Ok(days)
}

pub fn format_ymd(days: i64) -> String {
    let (y, m, d) = civil(days);
    format!("{y:04}-{m:02}-{d:02}")
}

fn clean_optional_note(note: Option<&str>) -> Result<Option<String>> {
    match note.map(str::trim).filter(|s| !s.is_empty()) {
        None => Ok(None),
        Some(text) if text.chars().count() > MAX_NOTE_LEN => {
            Err(anyhow!("note must be {MAX_NOTE_LEN} characters or fewer"))
        }
        Some(text) => Ok(Some(text.to_string())),
    }
}

fn new_id(prefix: &str) -> String {
    let ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = ID_SEQ.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}_{ms}_{seq}")
}

// ── analytics builder ─────────────────────────────────────────────────────────

#[derive(Clone, Copy)]
struct MetricSpec {
    key: &'static str,
    label: &'static str,
    unit: &'static str,
    same_day: bool,
    higher_is_better: bool,
    neutral_eps: f64,
    decimals: i32,
    extract: fn(&DayMetrics) -> Option<f64>,
}

const IMPACT_METRICS: &[MetricSpec] = &[
    MetricSpec {
        key: "sleep_score",
        label: "Sleep score",
        unit: "pts",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.sleep_score,
    },
    MetricSpec {
        key: "deep_pct",
        label: "Deep sleep",
        unit: "%",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.deep_pct,
    },
    MetricSpec {
        key: "rem_pct",
        label: "REM sleep",
        unit: "%",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.rem_pct,
    },
    MetricSpec {
        key: "efficiency_pct",
        label: "Efficiency",
        unit: "%",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.efficiency_pct,
    },
    MetricSpec {
        key: "hrv_ms",
        label: "HRV",
        unit: "ms",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.hrv_ms,
    },
    MetricSpec {
        key: "rhr_bpm",
        label: "Lowest HR",
        unit: "bpm",
        same_day: false,
        higher_is_better: false,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.rhr_bpm,
    },
    MetricSpec {
        key: "skin_temp_c",
        label: "Skin temp",
        unit: "°C",
        same_day: false,
        higher_is_better: false,
        neutral_eps: 0.05,
        decimals: 2,
        extract: |m| m.skin_temp_c,
    },
    MetricSpec {
        key: "daytime_stress_min",
        label: "Daytime stress",
        unit: "min",
        same_day: true,
        higher_is_better: false,
        neutral_eps: 1.0,
        decimals: 0,
        extract: |m| m.daytime_stress_min,
    },
];

const EXPERIMENT_METRICS: &[MetricSpec] = &[
    MetricSpec {
        key: "readiness_score",
        label: "Readiness",
        unit: "pts",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.readiness_score,
    },
    MetricSpec {
        key: "sleep_score",
        label: "Sleep score",
        unit: "pts",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.sleep_score,
    },
    MetricSpec {
        key: "hrv_ms",
        label: "HRV",
        unit: "ms",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.hrv_ms,
    },
    MetricSpec {
        key: "rhr_bpm",
        label: "Lowest HR",
        unit: "bpm",
        same_day: false,
        higher_is_better: false,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.rhr_bpm,
    },
    MetricSpec {
        key: "deep_pct",
        label: "Deep sleep",
        unit: "%",
        same_day: false,
        higher_is_better: true,
        neutral_eps: 0.5,
        decimals: 1,
        extract: |m| m.deep_pct,
    },
    MetricSpec {
        key: "daytime_stress_min",
        label: "Daytime stress",
        unit: "min",
        same_day: true,
        higher_is_better: false,
        neutral_eps: 1.0,
        decimals: 0,
        extract: |m| m.daytime_stress_min,
    },
];

/// Build the `"tags"` section embedded in `build_summary()`.
/// `reference_day` is the local calendar day (days since 1970-01-01) used to classify
/// experiments as `upcoming`, `active`, or `completed`.
pub fn build_tags_section(
    journal: &TagsJournal,
    metrics_by_day: &BTreeMap<i64, DayMetrics>,
    reference_day: i64,
) -> Value {
    let mut entries_by_day: BTreeMap<String, Vec<Value>> = BTreeMap::new();
    let mut tag_days: BTreeMap<String, BTreeSet<i64>> = BTreeMap::new();
    let mut tag_labels: BTreeMap<String, String> = BTreeMap::new();
    let mut tag_counts: BTreeMap<String, usize> = BTreeMap::new();

    for entry in &journal.entries {
        if let Ok(day_idx) = parse_ymd(&entry.day) {
            entries_by_day
                .entry(entry.day.clone())
                .or_default()
                .push(entry.to_json());
            tag_days.entry(entry.tag.clone()).or_default().insert(day_idx);
            tag_labels
                .entry(entry.tag.clone())
                .or_insert_with(|| entry.label.clone());
            *tag_counts.entry(entry.tag.clone()).or_default() += 1;
        }
    }

    // Catalog: built-in presets first, then any custom tags sorted alphabetically.
    let mut catalog: Vec<Value> = Vec::new();
    let mut seen_slugs: BTreeSet<String> = BTreeSet::new();
    for preset in PRESET_TAGS {
        seen_slugs.insert(preset.slug.to_string());
        catalog.push(json!({
            "slug": preset.slug,
            "label": preset.label,
            "builtin": true,
            "count": tag_counts.get(preset.slug).copied().unwrap_or(0),
        }));
    }
    for (slug, label) in &tag_labels {
        if seen_slugs.insert(slug.clone()) {
            catalog.push(json!({
                "slug": slug,
                "label": label,
                "builtin": false,
                "count": tag_counts.get(slug).copied().unwrap_or(0),
            }));
        }
    }

    // Per-tag impact analytics.
    let mut impacts: Vec<(bool, usize, String, Value)> = Vec::new();
    for (tag, days) in &tag_days {
        let label = tag_labels
            .get(tag)
            .cloned()
            .unwrap_or_else(|| display_label_for_tag(tag, None));
        let mut metric_rows = Vec::new();
        let mut any_sufficient = false;
        for spec in IMPACT_METRICS {
            let row = compute_tag_metric_impact(days, metrics_by_day, spec);
            if row["confidence"].as_str() != Some("insufficient") {
                any_sufficient = true;
            }
            metric_rows.push(row);
        }
        let val = json!({
            "tag": tag,
            "label": label,
            "tagged_days": days.len(),
            "min_samples": MIN_IMPACT_SAMPLES,
            "sufficient_data": any_sufficient,
            "metrics": metric_rows,
        });
        impacts.push((any_sufficient, days.len(), label, val));
    }
    impacts.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)).then_with(|| a.2.cmp(&b.2)));
    let impacts_json: Vec<Value> = impacts.into_iter().map(|t| t.3).collect();

    // Experiments.
    let experiments_json: Vec<Value> = journal
        .experiments
        .iter()
        .filter_map(|exp| compute_experiment_summary(exp, &tag_days, &tag_labels, metrics_by_day, reference_day))
        .collect();

    json!({
        "entries_by_day": entries_by_day,
        "notes_by_day": journal.notes,
        "catalog": catalog,
        "impacts": impacts_json,
        "experiments": experiments_json,
        "baseline_window_days": BASELINE_WINDOW_DAYS,
        "min_samples": MIN_IMPACT_SAMPLES,
    })
}

fn round_dp(v: f64, dp: i32) -> f64 {
    let m = 10f64.powi(dp);
    (v * m).round() / m
}

fn compute_tag_metric_impact(
    tagged_days: &BTreeSet<i64>,
    metrics_by_day: &BTreeMap<i64, DayMetrics>,
    spec: &MetricSpec,
) -> Value {
    let offset = if spec.same_day { 0 } else { 1 };
    let target_days: BTreeSet<i64> = tagged_days.iter().map(|&d| d + offset).collect();

    let mut tagged_vals: Vec<f64> = Vec::new();
    let mut tagged_targets: Vec<i64> = Vec::new();
    for &td in &target_days {
        if let Some(v) = metrics_by_day
            .get(&td)
            .and_then(spec.extract)
            .filter(|v| v.is_finite())
        {
            tagged_vals.push(v);
            tagged_targets.push(td);
        }
    }

    // Untagged comparison observations within ±BASELINE_WINDOW_DAYS of any observed tagged day.
    let mut baseline_vals: Vec<f64> = Vec::new();
    if !tagged_targets.is_empty() {
        for (&d, m) in metrics_by_day {
            if target_days.contains(&d) {
                continue;
            }
            let near_tagged = tagged_targets
                .iter()
                .any(|&td| (d - td).abs() <= BASELINE_WINDOW_DAYS);
            if !near_tagged {
                continue;
            }
            if let Some(v) = (spec.extract)(m).filter(|v| v.is_finite()) {
                baseline_vals.push(v);
            }
        }
    }

    let n = tagged_vals.len();
    let baseline_n = baseline_vals.len();
    let sufficient = n >= MIN_IMPACT_SAMPLES && baseline_n >= MIN_IMPACT_SAMPLES;

    let (tagged_mean, baseline_mean, mean_delta, median_delta, p_value, cohens_d, confidence, direction) =
        if sufficient {
            let tm = mean(&tagged_vals).unwrap();
            let bm = mean(&baseline_vals).unwrap();
            let (md, med_d, p, d) = welch_stats(&tagged_vals, &baseline_vals);
            let conf = classify_confidence(n, baseline_n, p, d);
            let dir = if md.abs() < spec.neutral_eps {
                "neutral"
            } else if (md > 0.0) == spec.higher_is_better {
                "better"
            } else {
                "worse"
            };
            (
                Some(round_dp(tm, spec.decimals)),
                Some(round_dp(bm, spec.decimals)),
                Some(round_dp(md, spec.decimals)),
                Some(round_dp(med_d, spec.decimals)),
                p.map(|x| round_dp(x, 4)),
                d.map(|x| round_dp(x, 2)),
                conf,
                dir,
            )
        } else {
            (None, None, None, None, None, None, "insufficient", "neutral")
        };

    json!({
        "key": spec.key,
        "label": spec.label,
        "unit": spec.unit,
        "alignment": if spec.same_day { "same_day" } else { "next_night" },
        "higher_is_better": spec.higher_is_better,
        "n": n,
        "baseline_n": baseline_n,
        "min_samples": MIN_IMPACT_SAMPLES,
        "tagged_mean": tagged_mean,
        "baseline_mean": baseline_mean,
        "mean_delta": mean_delta,
        "median_delta": median_delta,
        "p_value": p_value,
        "cohens_d": cohens_d,
        "confidence": confidence,
        "direction": direction,
    })
}

fn compute_experiment_summary(
    exp: &Experiment,
    tag_days: &BTreeMap<String, BTreeSet<i64>>,
    tag_labels: &BTreeMap<String, String>,
    metrics_by_day: &BTreeMap<i64, DayMetrics>,
    reference_day: i64,
) -> Option<Value> {
    let start = parse_ymd(&exp.start_day).ok()?;
    let end = parse_ymd(&exp.end_day).ok()?;
    let total_days = (end - start + 1).max(1);
    let (status, elapsed_days) = if reference_day < start {
        ("upcoming", 0)
    } else if reference_day <= end {
        ("active", (reference_day - start + 1).clamp(0, total_days))
    } else {
        ("completed", total_days)
    };
    let baseline_start = start - exp.baseline_days as i64;
    let baseline_end = start - 1;
    let tagged_in_window = tag_days
        .get(&exp.tag)
        .map(|days| days.range(start..=end).count())
        .unwrap_or(0);
    let tag_label = tag_labels
        .get(&exp.tag)
        .cloned()
        .unwrap_or_else(|| display_label_for_tag(&exp.tag, None));

    let metrics: Vec<Value> = EXPERIMENT_METRICS
        .iter()
        .map(|spec| {
            let offset = if spec.same_day { 0 } else { 1 };
            let mut base_vals = Vec::new();
            for d in (baseline_start + offset)..=(baseline_end + offset) {
                if let Some(v) = metrics_by_day
                    .get(&d)
                    .and_then(spec.extract)
                    .filter(|v| v.is_finite())
                {
                    base_vals.push(v);
                }
            }
            let int_end = end.min(reference_day);
            let mut int_vals = Vec::new();
            if int_end >= start {
                for d in (start + offset)..=(int_end + offset) {
                    if let Some(v) = metrics_by_day
                        .get(&d)
                        .and_then(spec.extract)
                        .filter(|v| v.is_finite())
                    {
                        int_vals.push(v);
                    }
                }
            }
            let bm = mean(&base_vals);
            let im = mean(&int_vals);
            let (delta, direction) = match (im, bm) {
                (Some(iv), Some(bv)) => {
                    let dl = iv - bv;
                    let dir = if dl.abs() < spec.neutral_eps {
                        "neutral"
                    } else if (dl > 0.0) == spec.higher_is_better {
                        "better"
                    } else {
                        "worse"
                    };
                    (Some(round_dp(dl, spec.decimals)), dir)
                }
                _ => (None, "neutral"),
            };
            json!({
                "key": spec.key,
                "label": spec.label,
                "unit": spec.unit,
                "alignment": if spec.same_day { "same_day" } else { "next_night" },
                "higher_is_better": spec.higher_is_better,
                "baseline_n": base_vals.len(),
                "baseline_mean": bm.map(|x| round_dp(x, spec.decimals)),
                "intervention_n": int_vals.len(),
                "intervention_mean": im.map(|x| round_dp(x, spec.decimals)),
                "delta": delta,
                "direction": direction,
            })
        })
        .collect();

    Some(json!({
        "id": exp.id,
        "name": exp.name,
        "tag": exp.tag,
        "tag_label": tag_label,
        "start_day": exp.start_day,
        "end_day": exp.end_day,
        "baseline_days": exp.baseline_days,
        "note": exp.note,
        "status": status,
        "elapsed_days": elapsed_days,
        "total_days": total_days,
        "tagged_days_in_window": tagged_in_window,
        "metrics": metrics,
    }))
}

// ── Welch's t-test & effect size (pure Rust, no extra crates) ────────────────

fn sample_variance(vals: &[f64], mean_val: f64) -> f64 {
    if vals.len() < 2 {
        return 0.0;
    }
    let ss: f64 = vals.iter().map(|&x| (x - mean_val) * (x - mean_val)).sum();
    ss / (vals.len() as f64 - 1.0)
}

/// Returns `(mean_delta, median_delta, two_sided_p_value, cohens_d)` comparing `tagged - baseline`.
pub(crate) fn welch_stats(tagged: &[f64], baseline: &[f64]) -> (f64, f64, Option<f64>, Option<f64>) {
    let mt = mean(tagged).unwrap_or(0.0);
    let mb = mean(baseline).unwrap_or(0.0);
    let mean_delta = mt - mb;
    let median_delta = median_of(tagged).unwrap_or(mt) - median_of(baseline).unwrap_or(mb);
    let nt = tagged.len() as f64;
    let nb = baseline.len() as f64;
    if tagged.len() < 2 || baseline.len() < 2 {
        return (mean_delta, median_delta, None, None);
    }
    let vt = sample_variance(tagged, mt);
    let vb = sample_variance(baseline, mb);
    let pooled_var = (((nt - 1.0) * vt) + ((nb - 1.0) * vb)) / (nt + nb - 2.0);
    let cohens_d = (pooled_var > 1e-12).then(|| mean_delta / pooled_var.sqrt());
    let se_sq = vt / nt + vb / nb;
    let p_value = if se_sq <= 1e-12 {
        Some(if mean_delta.abs() <= 1e-9 { 1.0 } else { 0.0 })
    } else {
        let t_abs = mean_delta.abs() / se_sq.sqrt();
        let denom = (vt / nt).powi(2) / (nt - 1.0) + (vb / nb).powi(2) / (nb - 1.0);
        if denom <= 0.0 {
            Some(1.0)
        } else {
            let df = (se_sq * se_sq) / denom;
            Some(student_t_two_sided_p(t_abs, df))
        }
    };
    (mean_delta, median_delta, p_value, cohens_d)
}

fn classify_confidence(
    n: usize,
    baseline_n: usize,
    p_value: Option<f64>,
    cohens_d: Option<f64>,
) -> &'static str {
    if n < MIN_IMPACT_SAMPLES || baseline_n < MIN_IMPACT_SAMPLES {
        return "insufficient";
    }
    let (Some(p), Some(d)) = (p_value, cohens_d) else {
        return "low";
    };
    let abs_d = d.abs();
    if n >= 10 && baseline_n >= 10 && p < 0.05 && abs_d >= 0.4 {
        "high"
    } else if n >= 5 && baseline_n >= 5 && p < 0.10 && abs_d >= 0.25 {
        "medium"
    } else {
        "low"
    }
}

/// Two-sided p-value for Student's t distribution: `I_{df/(df + t²)}(df/2, 1/2)`.
pub(crate) fn student_t_two_sided_p(t_abs: f64, df: f64) -> f64 {
    if !t_abs.is_finite() || !df.is_finite() || df <= 0.0 {
        return 1.0;
    }
    let x = df / (df + t_abs * t_abs);
    betainc(df * 0.5, 0.5, x).clamp(0.0, 1.0)
}

/// Lanczos approximation of `ln(Gamma(z))` (Numerical Recipes §6.1).
fn ln_gamma(z: f64) -> f64 {
    const COEFFS: [f64; 9] = [
        0.999_999_999_999_809_9,
        676.520_368_121_885_1,
        -1_259.139_216_722_402_8,
        771.323_428_777_653_1,
        -176.615_029_162_140_6,
        12.507_343_278_686_905,
        -0.138_571_095_265_720_12,
        9.984_369_578_019_572e-6,
        1.505_632_735_149_311_6e-7,
    ];
    if z < 0.5 {
        std::f64::consts::PI.ln() - (std::f64::consts::PI * z).sin().ln() - ln_gamma(1.0 - z)
    } else {
        let z = z - 1.0;
        let mut x = COEFFS[0];
        for (i, &c) in COEFFS[1..].iter().enumerate() {
            x += c / (z + (i + 1) as f64);
        }
        let t = z + 7.5;
        0.5 * (2.0 * std::f64::consts::PI).ln() + (z + 0.5) * t.ln() - t + x.ln()
    }
}

/// Regularized incomplete beta function `I_x(a, b)` via modified Lentz continued fraction.
fn betainc(a: f64, b: f64, x: f64) -> f64 {
    if x <= 0.0 {
        return 0.0;
    }
    if x >= 1.0 {
        return 1.0;
    }
    let bt = (ln_gamma(a + b) - ln_gamma(a) - ln_gamma(b) + a * x.ln() + b * (1.0 - x).ln()).exp();
    if x < (a + 1.0) / (a + b + 2.0) {
        bt * betacf(a, b, x) / a
    } else {
        1.0 - bt * betacf(b, a, 1.0 - x) / b
    }
}

fn betacf(a: f64, b: f64, x: f64) -> f64 {
    const MAX_IT: usize = 200;
    const EPS: f64 = 1e-12;
    const FPMIN: f64 = 1e-300;
    let qab = a + b;
    let qap = a + 1.0;
    let qam = a - 1.0;
    let mut c = 1.0;
    let mut d = 1.0 - qab * x / qap;
    if d.abs() < FPMIN {
        d = FPMIN;
    }
    d = 1.0 / d;
    let mut h = d;
    for m in 1..=MAX_IT {
        let mf = m as f64;
        let m2 = 2.0 * mf;
        let aa = mf * (b - mf) * x / ((qam + m2) * (a + m2));
        d = 1.0 + aa * d;
        if d.abs() < FPMIN {
            d = FPMIN;
        }
        c = 1.0 + aa / c;
        if c.abs() < FPMIN {
            c = FPMIN;
        }
        d = 1.0 / d;
        h *= d * c;
        let aa = -(a + mf) * (qab + mf) * x / ((a + m2) * (qap + m2));
        d = 1.0 + aa * d;
        if d.abs() < FPMIN {
            d = FPMIN;
        }
        c = 1.0 + aa / c;
        if c.abs() < FPMIN {
            c = FPMIN;
        }
        d = 1.0 / d;
        let del = d * c;
        h *= del;
        if (del - 1.0).abs() < EPS {
            break;
        }
    }
    h
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_db_path(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "oura-tags-test-{label}-{}-{}",
            std::process::id(),
            ID_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("oura.db")
    }

    #[test]
    fn student_t_p_values_match_published_critical_values() {
        let cases = [
            (4.3027, 2.0),
            (2.2281, 10.0),
            (2.0423, 30.0),
            (1.9840, 100.0),
        ];
        for (t, df) in cases {
            let p = student_t_two_sided_p(t, df);
            assert!((p - 0.05).abs() < 0.002, "df={df} t={t} gave p={p}");
        }
        assert!((student_t_two_sided_p(0.0, 12.0) - 1.0).abs() < 1e-9);
    }

    #[test]
    fn normalizes_custom_tags_and_validates_dates() {
        assert_eq!(normalize_tag_slug("  Late Meal! ").unwrap(), "late_meal");
        assert_eq!(normalize_tag_slug("Ice--Bath / AM").unwrap(), "ice_bath_am");
        assert!(normalize_tag_slug("!!!").is_err());
        assert_eq!(display_label_for_tag("late_meal", None), "Late meal");
        assert_eq!(
            display_label_for_tag("hot_yoga", Some("Hot Yoga")),
            "Hot Yoga"
        );
        assert!(parse_ymd("2026-02-28").is_ok());
        assert!(parse_ymd("2026-02-29").is_err());
        assert!(parse_ymd("2024-02-29").is_ok());
        assert!(parse_ymd("2026-13-01").is_err());
        assert!(parse_ymd("2026-1-1").is_err());
    }

    #[test]
    fn journal_crud_persists_next_to_db() {
        let db = temp_db_path("crud");
        let e1 = add_tag_entry(&db, "2026-12-20", "Alcohol", Some("Two glasses"), Some(1_797_793_200)).unwrap();
        assert_eq!(e1.tag, "alcohol");
        assert_eq!(e1.label, "Alcohol");
        let e2 = add_tag_entry(&db, "2026-12-21", "Herbal Tea", None, None).unwrap();
        assert_eq!(e2.tag, "herbal_tea");
        save_daily_note(&db, "2026-12-20", "Holiday dinner").unwrap();
        save_daily_note(&db, "2026-12-21", "   ").unwrap();
        let exp = create_experiment(&db, "Dry week", "alcohol", "2026-12-10", "2026-12-16", 14, Some("No drinks")).unwrap();

        let j = read_tags_journal(&db);
        assert_eq!(j.entries.len(), 2);
        assert_eq!(j.notes.get("2026-12-20").map(String::as_str), Some("Holiday dinner"));
        assert!(!j.notes.contains_key("2026-12-21"));
        assert_eq!(j.experiments.len(), 1);

        assert!(delete_tag_entry(&db, &e1.id).unwrap());
        assert!(!delete_tag_entry(&db, "missing").unwrap());
        assert!(delete_experiment(&db, &exp.id).unwrap());
        let j2 = read_tags_journal(&db);
        assert_eq!(j2.entries.len(), 1);
        assert!(j2.experiments.is_empty());

        let _ = std::fs::remove_dir_all(db.parent().unwrap());
    }

    #[test]
    fn aligns_evening_tags_to_next_night_and_stress_to_same_day() {
        let base = parse_ymd("2026-09-01").unwrap();
        let mut metrics = BTreeMap::new();
        let mut journal = TagsJournal::default();

        // Build 30 days: days 0,2,4,6,8,10,12,14,16,18,20,22 tagged "alcohol".
        // Next night (D+1) has higher RHR (+7 bpm), lower HRV (-15 ms), lower sleep score (-12).
        // Same day (D) has higher daytime stress (+25 min).
        for i in 0..30i64 {
            let d = base + i;
            let is_next_after_tag = i >= 1 && i <= 23 && (i - 1) % 2 == 0;
            let is_tag_day = i <= 22 && i % 2 == 0;
            let jitter = ((i % 3) as f64 - 1.0) * 1.2;
            metrics.insert(
                d,
                DayMetrics {
                    sleep_score: Some(if is_next_after_tag { 70.0 } else { 82.0 } + jitter),
                    deep_pct: Some(if is_next_after_tag { 14.0 } else { 19.0 } + jitter * 0.3),
                    rem_pct: Some(21.0 + jitter * 0.2),
                    efficiency_pct: Some(if is_next_after_tag { 82.0 } else { 90.0 } + jitter * 0.2),
                    hrv_ms: Some(if is_next_after_tag { 42.0 } else { 57.0 } + jitter),
                    rhr_bpm: Some(if is_next_after_tag { 59.0 } else { 52.0 } + jitter * 0.4),
                    skin_temp_c: Some(if is_next_after_tag { 34.4 } else { 34.1 } + jitter * 0.05),
                    readiness_score: Some(if is_next_after_tag { 72.0 } else { 85.0 } + jitter),
                    daytime_stress_min: Some(if is_tag_day { 60.0 } else { 35.0 } + jitter),
                },
            );
            if is_tag_day {
                journal.entries.push(TagEntry {
                    id: format!("t{i}"),
                    day: format_ymd(d),
                    timestamp_unix: None,
                    tag: "alcohol".into(),
                    label: "Alcohol".into(),
                    note: None,
                });
            }
        }
        // Add an outlier far outside ±60 days that must NOT pollute the baseline.
        metrics.insert(
            base + 180,
            DayMetrics {
                hrv_ms: Some(500.0),
                rhr_bpm: Some(120.0),
                sleep_score: Some(10.0),
                ..Default::default()
            },
        );

        let out = build_tags_section(&journal, &metrics, base + 29);
        let impact = out["impacts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["tag"] == "alcohol")
            .unwrap();
        assert_eq!(impact["sufficient_data"], true);
        assert_eq!(impact["tagged_days"], 12);

        let find_m = |k: &str| {
            impact["metrics"]
                .as_array()
                .unwrap()
                .iter()
                .find(|m| m["key"] == k)
                .unwrap()
        };
        let hrv = find_m("hrv_ms");
        assert_eq!(hrv["alignment"], "next_night");
        assert_eq!(hrv["n"], 12);
        assert_eq!(hrv["baseline_n"], 18, "far ±180d point must be excluded");
        assert!((hrv["mean_delta"].as_f64().unwrap() - (-15.0)).abs() < 1.0);
        assert_eq!(hrv["direction"], "worse");
        assert_eq!(hrv["confidence"], "high");

        let rhr = find_m("rhr_bpm");
        assert!((rhr["mean_delta"].as_f64().unwrap() - 7.0).abs() < 0.8);
        assert_eq!(rhr["direction"], "worse");
        assert_eq!(rhr["confidence"], "high");

        let stress = find_m("daytime_stress_min");
        assert_eq!(stress["alignment"], "same_day");
        assert!((stress["mean_delta"].as_f64().unwrap() - 25.0).abs() < 1.0);
        assert_eq!(stress["direction"], "worse");
        assert_eq!(stress["confidence"], "high");
    }

    #[test]
    fn small_sample_gating_prevents_fake_significance() {
        let base = parse_ymd("2026-10-01").unwrap();
        let mut metrics = BTreeMap::new();
        let mut journal = TagsJournal::default();
        for i in 0..20i64 {
            metrics.insert(
                base + i,
                DayMetrics {
                    sleep_score: Some(if i == 1 || i == 3 { 60.0 } else if i == 6 || i == 8 || i == 10 { 55.0 } else { 85.0 }),
                    hrv_ms: Some(if i == 6 || i == 8 || i == 10 { 30.0 } else { 60.0 }),
                    ..Default::default()
                },
            );
        }
        // Only 2 days for "sauna" -> insufficient (< 3).
        for d in [0, 2] {
            journal.entries.push(TagEntry {
                id: format!("s{d}"),
                day: format_ymd(base + d),
                timestamp_unix: None,
                tag: "sauna".into(),
                label: "Sauna".into(),
                note: None,
            });
        }
        // 3 days for "travel" -> sufficient for delta, but MUST stay "low" confidence (never medium/high on n=3).
        for d in [5, 7, 9] {
            journal.entries.push(TagEntry {
                id: format!("tr{d}"),
                day: format_ymd(base + d),
                timestamp_unix: None,
                tag: "travel".into(),
                label: "Travel".into(),
                note: None,
            });
        }

        let out = build_tags_section(&journal, &metrics, base + 19);
        let sauna = out["impacts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["tag"] == "sauna")
            .unwrap();
        assert_eq!(sauna["sufficient_data"], false);
        assert_eq!(sauna["tagged_days"], 2);
        let sauna_sleep = sauna["metrics"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["key"] == "sleep_score")
            .unwrap();
        assert_eq!(sauna_sleep["confidence"], "insufficient");
        assert!(sauna_sleep["mean_delta"].is_null());

        let travel = out["impacts"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["tag"] == "travel")
            .unwrap();
        assert_eq!(travel["sufficient_data"], true);
        let travel_hrv = travel["metrics"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["key"] == "hrv_ms")
            .unwrap();
        assert_eq!(travel_hrv["n"], 3);
        assert_eq!(travel_hrv["confidence"], "low");
    }

    #[test]
    fn experiment_compares_baseline_window_against_intervention_period() {
        let base = parse_ymd("2026-11-01").unwrap();
        let mut metrics = BTreeMap::new();
        for i in 0..30i64 {
            // Baseline days 0..=13 (wake nights 1..=14), intervention days 14..=20 (wake nights 15..=21).
            let in_int_sleep = (15..=21).contains(&i);
            let in_int_day = (14..=20).contains(&i);
            metrics.insert(
                base + i,
                DayMetrics {
                    readiness_score: Some(if in_int_sleep { 88.0 } else { 78.0 }),
                    sleep_score: Some(if in_int_sleep { 86.0 } else { 76.0 }),
                    hrv_ms: Some(if in_int_sleep { 64.0 } else { 54.0 }),
                    rhr_bpm: Some(if in_int_sleep { 49.0 } else { 53.0 }),
                    deep_pct: Some(if in_int_sleep { 22.0 } else { 17.0 }),
                    daytime_stress_min: Some(if in_int_day { 25.0 } else { 45.0 }),
                    ..Default::default()
                },
            );
        }
        let mut journal = TagsJournal::default();
        journal.experiments.push(Experiment {
            id: "e1".into(),
            name: "Magnesium glycinate".into(),
            tag: "magnesium".into(),
            start_day: format_ymd(base + 14),
            end_day: format_ymd(base + 20),
            baseline_days: 14,
            note: Some("400mg before bed".into()),
        });
        for i in 14..18 {
            journal.entries.push(TagEntry {
                id: format!("m{i}"),
                day: format_ymd(base + i),
                timestamp_unix: None,
                tag: "magnesium".into(),
                label: "Magnesium".into(),
                note: None,
            });
        }

        let active_out = build_tags_section(&journal, &metrics, base + 17);
        let exp_a = &active_out["experiments"][0];
        assert_eq!(exp_a["status"], "active");
        assert_eq!(exp_a["elapsed_days"], 4);
        assert_eq!(exp_a["total_days"], 7);
        assert_eq!(exp_a["tagged_days_in_window"], 4);

        let done_out = build_tags_section(&journal, &metrics, base + 25);
        let exp_d = &done_out["experiments"][0];
        assert_eq!(exp_d["status"], "completed");
        assert_eq!(exp_d["elapsed_days"], 7);
        let m_read = exp_d["metrics"].as_array().unwrap().iter().find(|m| m["key"] == "readiness_score").unwrap();
        assert_eq!(m_read["baseline_n"], 14);
        assert_eq!(m_read["intervention_n"], 7);
        assert_eq!(m_read["delta"], 10.0);
        assert_eq!(m_read["direction"], "better");
        let m_stress = exp_d["metrics"].as_array().unwrap().iter().find(|m| m["key"] == "daytime_stress_min").unwrap();
        assert_eq!(m_stress["delta"], -20.0);
        assert_eq!(m_stress["direction"], "better");
    }

    #[test]
    fn zero_variance_identical_samples_yield_low_confidence() {
        let a = vec![50.0, 50.0, 50.0, 50.0, 50.0];
        let b = vec![50.0, 50.0, 50.0, 50.0, 50.0];
        let (md, med_d, p, d) = welch_stats(&a, &b);
        assert_eq!(md, 0.0);
        assert_eq!(med_d, 0.0);
        assert_eq!(p, Some(1.0));
        assert!(d.is_none());
        assert_eq!(classify_confidence(5, 5, p, d), "low");
    }
}
