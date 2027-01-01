//! Open, on-device **Daytime Nap Auto-Detection** and user decision persistence.
//!
//! Strictly additive over existing bedtime detection (`bedtime_period` / `nights[]`):
//! this module never modifies or reclassifies existing nights. It scans only periods
//! **outside** recorded `nights[]` using two tiers:
//!
//! 1. **Tier 1 (`ring_sleep_signal`)**: Unclaimed ring sleep-mode runs (`15 min .. 3 h`)
//!    from `sleep_phase_data` (`0x5a`) or `sleep_period_information_2` (`0x6a`,
//!    `sleep_state == 1`) corroborated by nocturnal streams (`0x72` / `0x75` / `0x60`)
//!    that `beds_from_sleep_signal` skips (e.g. runs shorter than `MIN_DERIVED_BED_DS`).
//! 2. **Tier 2 (`daytime_auto`)**: Continuous 24/7 daytime detection on a 1-minute UTC
//!    grid from `activity_information` (`0x50` MET), `motion_event` (`0x47`), quality-gated
//!    heart rate (`0x80` `green_ibi_quality_event` / `0x5d` `hrv_event`), HRV (`0x5d` or
//!    green-beat fallback), and an optional `temp_event` (`0x46`) off-finger guard.
//!
//! Every detected nap starts as **`pending`** and does not credit Sleep Score, Sleep Debt,
//! Readiness, or Daytime Stress exclusion until the user confirms it (persisted in
//! `nap_decisions.json` next to `oura.db`, mirroring `bedtime_overrides.json`).

use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, Context, Result};
use serde_json::{json, Value};

use crate::{civil, date_label, hm, offset_seconds, ymd_label};

/// Minimum nap duration in seconds (15 minutes).
pub const MIN_NAP_S: f64 = 15.0 * 60.0;
/// Maximum nap duration in seconds (strictly under 3 hours, matching `MIN_BASELINE_SLEEP_DS`).
pub const MAX_NAP_S: f64 = 3.0 * 3600.0;
/// Minimum separation from an existing night's boundary before Tier 2 considers stillness
/// a separate nap (unless active waking movement occurred in between).
const NIGHT_BUFFER_S: f64 = 30.0 * 60.0;
/// Active movement threshold that proves the wearer got up between a night and a nap.
const ACTIVE_WAKE_MET: f64 = 1.5;
const ACTIVE_WAKE_MOTION_S: f64 = 10.0;

/// Off-finger non-wear thresholds.
const OFF_FINGER_MET_FLOOR: f64 = 0.50;
const OFF_FINGER_TEMP_C: f64 = 29.0;

/// Stillness thresholds for Tier 2 1-minute classification.
const STILL_MET_MAX: f64 = 1.05;
const STILL_MET_NO_MOTION_MAX: f64 = 1.02;
const STILL_MOTION_S_PER_MIN_MAX: f64 = 4.0;
const ULTRA_STILL_MOTION_S_PER_MIN: f64 = 1.0;
const ULTRA_STILL_MET: f64 = 0.96;
/// Brief postural shift minutes that can be bridged inside a still run.
const MAX_BRIDGE_GAP_MIN: i64 = 2;
const BRIDGE_MET_MAX: f64 = 1.40;
const BRIDGE_MOTION_S_MAX: f64 = 15.0;

/// Minimum pulse presence inside a Tier 2 candidate window to reject off-finger stillness.
const MIN_PULSE_MINUTE_FRAC: f64 = 0.25;
const MIN_PULSE_SLOTS_5M: usize = 2;
const MIN_PULSE_SAMPLES: usize = 2;

/// Minimum confidence score (0..=100) for Tier 2 to emit a pending nap suggestion.
pub const MIN_CONFIDENCE: f64 = 60.0;
const HIGH_CONFIDENCE: f64 = 78.0;

/// Causal baseline trailing windows (days).
const RHR_BASELINE_DAYS: i64 = 30;
const DAYTIME_HR_BASELINE_DAYS: i64 = 14;
const DAYTIME_HRV_BASELINE_DAYS: i64 = 30;

/// Plausible physiological bounds.
const MIN_BPM: f64 = 30.0;
const MAX_BPM: f64 = 220.0;
const MIN_RMSSD_MS: f64 = 5.0;
const MAX_RMSSD_MS: f64 = 300.0;

/// User decision status for a detected nap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NapStatus {
    Pending,
    Confirmed,
    Dismissed,
}

impl NapStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            NapStatus::Pending => "pending",
            NapStatus::Confirmed => "confirmed",
            NapStatus::Dismissed => "dismissed",
        }
    }

    pub fn from_str(s: &str) -> Option<Self> {
        match s {
            "pending" => Some(NapStatus::Pending),
            "confirmed" | "confirm" => Some(NapStatus::Confirmed),
            "dismissed" | "dismiss" => Some(NapStatus::Dismissed),
            _ => None,
        }
    }
}

/// Detection tier that produced the nap candidate.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NapSource {
    /// Ring firmware entered sleep mode (`sleep_phase_data` or `sleep_period_information_2`
    /// `sleep_state == 1` + nocturnal streams) for 15m–3h outside existing `nights[]`.
    RingSleepSignal,
    /// Continuous 24/7 daytime physiological + movement detector outside existing `nights[]`.
    DaytimeAuto,
}

impl NapSource {
    pub fn as_str(self) -> &'static str {
        match self {
            NapSource::RingSleepSignal => "ring_sleep_signal",
            NapSource::DaytimeAuto => "daytime_auto",
        }
    }
}

/// Persisted user decision in `nap_decisions.json`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NapDecision {
    pub status: NapStatus,
    pub start_unix: Option<i64>,
    pub end_unix: Option<i64>,
    pub updated_unix: Option<i64>,
}

/// Path to `nap_decisions.json` next to `oura.db`.
pub fn nap_decisions_path(db: &Path) -> PathBuf {
    db.parent()
        .unwrap_or(Path::new("."))
        .join("nap_decisions.json")
}

/// Read persisted nap decisions from `nap_decisions.json`. Missing or malformed files
/// yield an empty map so summary generation never fails.
pub fn read_nap_decisions(db: &Path) -> HashMap<String, NapDecision> {
    let mut out = HashMap::new();
    let Some(root) = std::fs::read_to_string(nap_decisions_path(db))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
    else {
        return out;
    };
    let map = root
        .get("naps")
        .and_then(Value::as_object)
        .or_else(|| root.as_object());
    let Some(map) = map else {
        return out;
    };
    for (id, v) in map {
        let Some(status) = v["status"].as_str().and_then(NapStatus::from_str) else {
            continue;
        };
        if status == NapStatus::Pending {
            continue;
        }
        let start_unix = v["start_unix"].as_i64();
        let end_unix = v["end_unix"].as_i64();
        let valid_bounds = match (start_unix, end_unix) {
            (Some(s), Some(e)) => {
                let dur = (e - s) as f64;
                dur >= MIN_NAP_S && dur <= MAX_NAP_S
            }
            (None, None) => true,
            _ => false,
        };
        let (s, e) = if valid_bounds {
            (start_unix, end_unix)
        } else {
            (None, None)
        };
        out.insert(
            id.clone(),
            NapDecision {
                status,
                start_unix: s,
                end_unix: e,
                updated_unix: v["updated_unix"].as_i64(),
            },
        );
    }
    out
}

/// Persist a user decision (`"confirm"` / `"confirmed"`, `"dismiss"` / `"dismissed"`, or
/// `"reset"` to clear) into `nap_decisions.json` atomically.
pub fn write_nap_decision(
    db: &Path,
    id: &str,
    action: &str,
    start_unix: Option<i64>,
    end_unix: Option<i64>,
) -> Result<Value> {
    let id = id.trim();
    if id.is_empty() {
        return Err(anyhow!("nap id is required"));
    }
    let path = nap_decisions_path(db);
    let mut map = match std::fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
    {
        Some(v) => v
            .get("naps")
            .and_then(Value::as_object)
            .cloned()
            .or_else(|| v.as_object().cloned())
            .unwrap_or_default(),
        None => serde_json::Map::new(),
    };

    match action {
        "reset" | "clear" | "pending" => {
            map.remove(id);
        }
        other => {
            let status = NapStatus::from_str(other)
                .filter(|&s| s != NapStatus::Pending)
                .ok_or_else(|| anyhow!("action must be confirm, dismiss, or reset"))?;
            if let (Some(s), Some(e)) = (start_unix, end_unix) {
                let dur = (e - s) as f64;
                if dur < MIN_NAP_S || dur > MAX_NAP_S {
                    return Err(anyhow!(
                        "nap duration must be between 15 minutes and 3 hours"
                    ));
                }
            } else if start_unix.is_some() != end_unix.is_some() {
                return Err(anyhow!(
                    "both start_unix and end_unix are required when adjusting nap times"
                ));
            }
            let now = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);
            let mut entry = json!({
                "status": status.as_str(),
                "updated_unix": now,
            });
            if let (Some(s), Some(e)) = (start_unix, end_unix) {
                entry["start_unix"] = json!(s);
                entry["end_unix"] = json!(e);
            }
            map.insert(id.to_string(), entry);
        }
    }

    let body = serde_json::to_vec_pretty(&json!({ "naps": Value::Object(map) }))?;
    static TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let seq = TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.{}.{seq}.tmp", std::process::id()));
    std::fs::write(&tmp, body).context("writing nap_decisions.json")?;
    if let Err(e) = std::fs::rename(&tmp, &path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e).context("renaming nap_decisions.json");
    }
    Ok(json!({ "ok": true }))
}

/// Raw wall-clock inputs collected by `build_summary` for nap detection.
pub struct Inputs<'a> {
    pub tz: f64,
    /// Existing `nights[]` `(start_unix, end_unix)` — untouched bedtime windows.
    pub night_windows: &'a [(f64, f64)],
    /// Ring `sleep_phase_data` runs resolved to `(start_unix, end_unix)`.
    pub ring_sleep_runs: &'a [(f64, f64)],
    /// `sleep_period_information_2` samples `(unix_s, sleep_state)`.
    pub sleep_state_samples: &'a [(f64, i64)],
    /// Nocturnal-mode support event timestamps (`0x72`, `0x75`, `0x60`, `0x6a`).
    pub sleep_support_times: &'a [f64],
    /// Raw MET per UTC minute: `utc_min -> (sum_met, count)`.
    pub met_by_utc_min: &'a BTreeMap<i64, (f64, u32)>,
    /// 24/7 `motion_event` (`0x47`) `(unix_s, motion_seconds)`.
    pub motion_samples: &'a [(f64, f64)],
    /// Trustworthy heart rate `(unix_s, hr_bpm)` from `0x80` (`quality == 1`) & `0x5d`.
    pub hr_samples: &'a [(f64, f64)],
    /// HRV RMSSD `(unix_s, rmssd_ms)` from `0x5d` (and any beat-derived fallback).
    pub hrv_samples: &'a [(f64, f64)],
    /// Optional skin temperature `(unix_s, max_temp_c)` for off-finger non-wear guard.
    pub temp_samples: &'a [(f64, f64)],
    /// Main-sleep lowest resting HR per local wake day (days since 1970).
    pub nocturnal_rhr_by_day: &'a BTreeMap<i64, f64>,
    /// Persisted user decisions from `nap_decisions.json`.
    pub decisions: &'a HashMap<String, NapDecision>,
}

/// One detected daytime nap (before optional neural staging and Sleep Score delta preview).
#[derive(Clone, Debug)]
pub struct DetectedNap {
    pub id: String,
    pub wake_day: i64,
    pub wake_ymd: String,
    pub date: String,
    pub start_unix: f64,
    pub end_unix: f64,
    pub start: String,
    pub end: String,
    pub duration_min: f64,
    pub asleep_min: f64,
    pub source: NapSource,
    pub status: NapStatus,
    pub confidence_pct: f64,
    pub confidence_tier: &'static str,
    pub hr_avg: Option<f64>,
    pub hr_min: Option<f64>,
    pub hr_drop_bpm: Option<f64>,
    pub hrv_ms: Option<f64>,
    pub staged: bool,
    pub deep_pct: Option<f64>,
    pub light_pct: Option<f64>,
    pub rem_pct: Option<f64>,
    pub wake_pct: Option<f64>,
    pub stages_5min: Option<Vec<i64>>,
    pub signals: Vec<String>,
    pub estimated_sleep_score_delta: Option<f64>,
}

impl DetectedNap {
    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id,
            "wake_ymd": self.wake_ymd,
            "date": self.date,
            "start_unix": self.start_unix.round() as i64,
            "end_unix": self.end_unix.round() as i64,
            "start": self.start,
            "end": self.end,
            "duration_min": self.duration_min.round() as i64,
            "asleep_min": self.asleep_min.round() as i64,
            "source": self.source.as_str(),
            "status": self.status.as_str(),
            "confidence_pct": self.confidence_pct.round() as i64,
            "confidence_tier": self.confidence_tier,
            "hr_avg": self.hr_avg.map(|x| x.round()),
            "hr_min": self.hr_min.map(|x| x.round()),
            "hr_drop_bpm": self.hr_drop_bpm.map(|x| x.round()),
            "hrv_ms": self.hrv_ms.map(|x| x.round()),
            "staged": self.staged,
            "deep_pct": self.deep_pct.map(|x| x.round()),
            "light_pct": self.light_pct.map(|x| x.round()),
            "rem_pct": self.rem_pct.map(|x| x.round()),
            "wake_pct": self.wake_pct.map(|x| x.round()),
            "stages_5min": self.stages_5min,
            "signals": self.signals,
            "estimated_sleep_score_delta": self.estimated_sleep_score_delta.map(|x| x.round()),
        })
    }
}

#[derive(Default, Clone)]
struct MinuteBin {
    met_sum: f64,
    met_n: u32,
    motion_sum: f64,
    motion_n: u32,
    hr_vals: Vec<f64>,
    hrv_vals: Vec<f64>,
    max_temp: Option<f64>,
}

impl MinuteBin {
    fn met(&self) -> Option<f64> {
        (self.met_n > 0).then(|| self.met_sum / self.met_n as f64)
    }

    /// Total motion seconds scaled to a 60-second minute (`0x47` emits 30 s packets).
    fn motion_per_min(&self) -> Option<f64> {
        if self.motion_n == 0 {
            return None;
        }
        let mean_30s = self.motion_sum / self.motion_n as f64;
        Some(mean_30s * 2.0)
    }

    fn is_off_finger(&self) -> bool {
        if let Some(m) = self.met() {
            if m < OFF_FINGER_MET_FLOOR {
                return true;
            }
        }
        if let Some(t) = self.max_temp {
            if t < OFF_FINGER_TEMP_C {
                return true;
            }
        }
        false
    }

    fn is_still(&self) -> bool {
        if self.is_off_finger() {
            return false;
        }
        match (self.motion_per_min(), self.met()) {
            (Some(mot), Some(m)) => mot <= STILL_MOTION_S_PER_MIN_MAX && m <= STILL_MET_MAX,
            (Some(mot), None) => mot <= STILL_MOTION_S_PER_MIN_MAX,
            (None, Some(m)) => m <= STILL_MET_NO_MOTION_MAX,
            (None, None) => false,
        }
    }

    fn is_ultra_still(&self) -> bool {
        if !self.is_still() {
            return false;
        }
        match (self.motion_per_min(), self.met()) {
            (Some(mot), Some(m)) => mot <= ULTRA_STILL_MOTION_S_PER_MIN && m <= 1.00,
            (Some(mot), None) => mot <= ULTRA_STILL_MOTION_S_PER_MIN,
            (None, Some(m)) => m <= ULTRA_STILL_MET,
            (None, None) => false,
        }
    }

    fn is_bridgeable(&self) -> bool {
        if self.is_off_finger() {
            return false;
        }
        let met_ok = self.met().map_or(true, |m| m <= BRIDGE_MET_MAX);
        let mot_ok = self
            .motion_per_min()
            .map_or(true, |mot| mot <= BRIDGE_MOTION_S_MAX);
        met_ok && mot_ok
    }

    fn is_active_awake(&self) -> bool {
        self.met().map_or(false, |m| m >= ACTIVE_WAKE_MET)
            || self
                .motion_per_min()
                .map_or(false, |mot| mot >= ACTIVE_WAKE_MOTION_S)
    }
}

fn median(vals: &[f64]) -> Option<f64> {
    let mut v: Vec<f64> = vals.iter().copied().filter(|x| x.is_finite()).collect();
    if v.is_empty() {
        return None;
    }
    v.sort_by(f64::total_cmp);
    let mid = v.len() / 2;
    if v.len() % 2 == 1 {
        Some(v[mid])
    } else {
        Some((v[mid - 1] + v[mid]) / 2.0)
    }
}

fn overlaps_any(start: f64, end: f64, windows: &[(f64, f64)]) -> bool {
    windows.iter().any(|&(ws, we)| ws < end && start < we)
}

fn overlap_ratio(a0: f64, a1: f64, b0: f64, b1: f64) -> f64 {
    let inter = (a1.min(b1) - a0.max(b0)).max(0.0);
    let min_dur = (a1 - a0).min(b1 - b0).max(1.0);
    inter / min_dur
}

fn local_day_of(unix_s: f64, tz: f64) -> i64 {
    (unix_s.round() as i64 + offset_seconds(tz)).div_euclid(86_400)
}

fn bucket_5m(unix_s: f64) -> i64 {
    (unix_s / 300.0).round() as i64 * 300
}

fn causal_median_from_map(
    by_day: &BTreeMap<i64, f64>,
    day: i64,
    lookback_days: i64,
    allow_same_day_fallback: bool,
) -> Option<f64> {
    let start = day - lookback_days;
    let prior: Vec<f64> = by_day
        .range(start..day)
        .map(|(_, &v)| v)
        .collect();
    if prior.len() >= 3 {
        return median(&prior);
    }
    if allow_same_day_fallback {
        let with_same: Vec<f64> = by_day
            .range(start..=day)
            .map(|(_, &v)| v)
            .collect();
        return median(&with_same);
    }
    median(&prior)
}

fn causal_median_from_vecs(
    by_day: &BTreeMap<i64, Vec<f64>>,
    day: i64,
    lookback_days: i64,
) -> Option<f64> {
    let start = day - lookback_days;
    let mut vals: Vec<f64> = Vec::new();
    for (_, dv) in by_day.range(start..day) {
        vals.extend_from_slice(dv);
    }
    if vals.len() >= 6 {
        return median(&vals);
    }
    if let Some(today) = by_day.get(&day) {
        vals.extend_from_slice(today);
    }
    if vals.len() >= 4 {
        median(&vals)
    } else {
        None
    }
}

/// Detect Tier 1 unclaimed ring sleep-mode runs (`15 min .. 3 h`) outside `night_windows`.
fn detect_tier1_ring_naps(inputs: &Inputs) -> Vec<(f64, f64, Vec<String>)> {
    let mut runs: Vec<(f64, f64, Vec<String>)> = Vec::new();

    // 1a. Unclaimed `sleep_phase_data` runs (e.g. < 1 h runs skipped by beds_from_sleep_signal)
    for &(s, e) in inputs.ring_sleep_runs {
        let dur = e - s;
        if dur < MIN_NAP_S || dur >= MAX_NAP_S {
            continue;
        }
        if overlaps_any(s, e, inputs.night_windows) {
            continue;
        }
        let mins = (dur / 60.0).round() as i64;
        runs.push((
            s,
            e,
            vec![format!("Ring recorded sleep phases for {mins} min")],
        ));
    }

    // 1b. Contiguous `sleep_period_information_2` (`sleep_state == 1`) runs corroborated
    // by nocturnal streams outside existing nights and 1a runs.
    if inputs.sleep_state_samples.len() >= 3 {
        let mut sorted: Vec<(f64, i64)> = inputs.sleep_state_samples.to_vec();
        sorted.sort_by(|a, b| a.0.total_cmp(&b.0));

        // Smooth with a 3-sample majority so one restless sample doesn't split a short nap.
        let asleep_at = |i: usize| -> bool {
            let lo = i.saturating_sub(1);
            let hi = (i + 2).min(sorted.len());
            let slice = &sorted[lo..hi];
            slice.iter().filter(|(_, st)| *st == 1).count() * 2 > slice.len()
        };

        let mut spans: Vec<(f64, f64)> = Vec::new();
        for i in 0..sorted.len() {
            if !asleep_at(i) {
                continue;
            }
            let t = sorted[i].0;
            match spans.last_mut() {
                // Bridge gaps up to 5 min inside a short nap sleep_state run.
                Some(last) if t - last.1 <= 5.0 * 60.0 => last.1 = t,
                _ => spans.push((t, t)),
            }
        }

        let existing_tier1: Vec<(f64, f64)> = runs.iter().map(|(s, e, _)| (*s, *e)).collect();
        for (s, e) in spans {
            // Each sleep_period_information_2 sample represents ~30–60 s; include trailing 30 s.
            let end = e + 30.0;
            let dur = end - s;
            if dur < MIN_NAP_S || dur >= MAX_NAP_S {
                continue;
            }
            if overlaps_any(s, end, inputs.night_windows) || overlaps_any(s, end, &existing_tier1) {
                continue;
            }
            let corroborated = inputs
                .sleep_support_times
                .iter()
                .filter(|&&t| t >= s - 60.0 && t <= end + 60.0)
                .count()
                >= 3;
            if !corroborated {
                continue;
            }
            let mins = (dur / 60.0).round() as i64;
            runs.push((
                s,
                end,
                vec![format!("Ring sleep sensor flagged {mins} min of sleep")],
            ));
        }
    }

    runs.sort_by(|a, b| a.0.total_cmp(&b.0));
    runs
}

/// Check whether a Tier 2 candidate window is safely separated from every existing night
/// (either >= 30 min away, or separated by clear active waking movement).
fn separated_from_nights(
    start_unix: f64,
    end_unix: f64,
    night_windows: &[(f64, f64)],
    bins: &BTreeMap<i64, MinuteBin>,
) -> bool {
    for &(ns, ne) in night_windows {
        if ns < end_unix && start_unix < ne {
            return false;
        }
        // Candidate starts shortly after night ended
        if start_unix >= ne && start_unix - ne < NIGHT_BUFFER_S {
            let m0 = (ne / 60.0).floor() as i64;
            let m1 = (start_unix / 60.0).ceil() as i64;
            let got_up = (m0..=m1)
                .filter_map(|m| bins.get(&m))
                .any(MinuteBin::is_active_awake);
            if !got_up {
                return false;
            }
        }
        // Candidate ends shortly before night started
        if end_unix <= ns && ns - end_unix < NIGHT_BUFFER_S {
            let m0 = (end_unix / 60.0).floor() as i64;
            let m1 = (ns / 60.0).ceil() as i64;
            let active_between = (m0..=m1)
                .filter_map(|m| bins.get(&m))
                .any(MinuteBin::is_active_awake);
            if !active_between {
                return false;
            }
        }
    }
    true
}

fn match_decision<'a>(
    id: &str,
    start_unix: f64,
    end_unix: f64,
    decisions: &'a HashMap<String, NapDecision>,
) -> Option<(&'a str, &'a NapDecision)> {
    if let Some((k, d)) = decisions.get_key_value(id) {
        return Some((k.as_str(), d));
    }
    let mut best: Option<(f64, &'a str, &'a NapDecision)> = None;
    for (k, d) in decisions {
        let (Some(ds), Some(de)) = (d.start_unix, d.end_unix) else {
            continue;
        };
        let r = overlap_ratio(start_unix, end_unix, ds as f64, de as f64);
        if r >= 0.50 && best.map_or(true, |(br, _, _)| r > br) {
            best = Some((r, k.as_str(), d));
        }
    }
    best.map(|(_, k, d)| (k, d))
}

fn conservative_asleep_min(
    start_unix: f64,
    end_unix: f64,
    sleep_state_samples: &[(f64, i64)],
) -> f64 {
    let dur_min = ((end_unix - start_unix) / 60.0).max(0.0);
    // If the ring's own sleep_state covers this window, count its asleep minutes.
    let in_win: Vec<i64> = sleep_state_samples
        .iter()
        .filter(|&&(t, _)| t >= start_unix && t <= end_unix)
        .map(|&(_, st)| st)
        .collect();
    if in_win.len() >= 10 {
        let asleep_frac =
            in_win.iter().filter(|&&st| st == 1).count() as f64 / in_win.len() as f64;
        return (dur_min * asleep_frac).round().max(1.0);
    }
    // Otherwise deduct ~3 min onset/wake transition (floored at 80% of window).
    (dur_min - 3.0).max(dur_min * 0.80).round().max(1.0)
}

/// Run the two-tier additive daytime nap detector and reconcile against `nap_decisions.json`.
pub fn detect(inputs: &Inputs) -> Vec<DetectedNap> {
    // ── 1. Build 1-minute UTC bins across all daytime streams ─────────────────
    let mut bins: BTreeMap<i64, MinuteBin> = BTreeMap::new();
    for (&utc_min, &(sum_met, cnt)) in inputs.met_by_utc_min {
        let b = bins.entry(utc_min).or_default();
        b.met_sum += sum_met;
        b.met_n += cnt;
    }
    for &(t, mot) in inputs.motion_samples {
        if !t.is_finite() || !mot.is_finite() || mot < 0.0 {
            continue;
        }
        let m = (t / 60.0).floor() as i64;
        let b = bins.entry(m).or_default();
        b.motion_sum += mot.min(30.0);
        b.motion_n += 1;
    }
    for &(t, bpm) in inputs.hr_samples {
        if !t.is_finite() || !(MIN_BPM..=MAX_BPM).contains(&bpm) {
            continue;
        }
        let m = (t / 60.0).floor() as i64;
        bins.entry(m).or_default().hr_vals.push(bpm);
    }
    for &(t, rmssd) in inputs.hrv_samples {
        if !t.is_finite() || !(MIN_RMSSD_MS..=MAX_RMSSD_MS).contains(&rmssd) {
            continue;
        }
        let m = (t / 60.0).floor() as i64;
        bins.entry(m).or_default().hrv_vals.push(rmssd);
    }
    for &(t, tc) in inputs.temp_samples {
        if !t.is_finite() || !(15.0..=45.0).contains(&tc) {
            continue;
        }
        let m = (t / 60.0).floor() as i64;
        let slot = &mut bins.entry(m).or_default().max_temp;
        *slot = Some(slot.map_or(tc, |cur| cur.max(tc)));
    }

    // ── 2. Build causal awake sedentary HR & HRV baselines per local day ──────
    let mut sedentary_hr_by_day: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
    let mut sedentary_hrv_by_day: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
    for (&utc_min, bin) in &bins {
        let mid_unix = utc_min as f64 * 60.0 + 30.0;
        if overlaps_any(mid_unix - 30.0, mid_unix + 30.0, inputs.night_windows) {
            continue;
        }
        if bin.is_off_finger() {
            continue;
        }
        let is_sedentary = bin
            .met()
            .map_or(true, |m| (OFF_FINGER_MET_FLOOR..=1.50).contains(&m));
        if !is_sedentary {
            continue;
        }
        let day = local_day_of(mid_unix, inputs.tz);
        if let Some(med_hr) = median(&bin.hr_vals) {
            sedentary_hr_by_day.entry(day).or_default().push(med_hr);
        }
        if let Some(med_hrv) = median(&bin.hrv_vals) {
            sedentary_hrv_by_day.entry(day).or_default().push(med_hrv);
        }
    }

    // Helper to summarize HR/HRV inside `[start_unix, end_unix]`.
    let window_physiology = |start_unix: f64, end_unix: f64| -> (Option<f64>, Option<f64>, Option<f64>, usize, usize) {
        let m0 = (start_unix / 60.0).floor() as i64;
        let m1 = ((end_unix - 1.0) / 60.0).floor() as i64;
        let mut hr_all: Vec<f64> = Vec::new();
        let mut hrv_all: Vec<f64> = Vec::new();
        let mut hr_min_bins = 0usize;
        let mut slots_5m: std::collections::HashSet<i64> = Default::default();
        let mut slot_hr: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
        for m in m0..=m1 {
            if let Some(b) = bins.get(&m) {
                if !b.hr_vals.is_empty() {
                    hr_min_bins += 1;
                    slots_5m.insert(m.div_euclid(5));
                    if let Some(med) = median(&b.hr_vals) {
                        hr_all.push(med);
                        slot_hr.entry(m.div_euclid(5)).or_default().push(med);
                    }
                }
                if let Some(med) = median(&b.hrv_vals) {
                    hrv_all.push(med);
                }
            }
        }
        let hr_med = median(&hr_all);
        let hr_low = slot_hr
            .values()
            .filter_map(|v| median(v))
            .fold(f64::INFINITY, f64::min);
        let hr_min = hr_low.is_finite().then_some(hr_low).or_else(|| {
            hr_all
                .iter()
                .copied()
                .reduce(f64::min)
        });
        let hrv_med = median(&hrv_all);
        (hr_med, hr_min, hrv_med, hr_min_bins, slots_5m.len())
    };

    let mut raw_candidates: Vec<(f64, f64, NapSource, f64, Vec<String>, Option<f64>)> = Vec::new();

    // ── 3. Tier 1: Unclaimed ring sleep-mode runs ─────────────────────────────
    let tier1 = detect_tier1_ring_naps(inputs);
    let tier1_windows: Vec<(f64, f64)> = tier1.iter().map(|(s, e, _)| (*s, *e)).collect();
    for (s, e, mut signals) in tier1 {
        let day = local_day_of(e, inputs.tz);
        let (hr_med, hr_min, _hrv_med, _, _) = window_physiology(s, e);
        let day_hr_base = causal_median_from_vecs(&sedentary_hr_by_day, day, DAYTIME_HR_BASELINE_DAYS);
        let hr_drop = match (day_hr_base, hr_med) {
            (Some(base), Some(med)) if base > med => Some(base - med),
            _ => None,
        };
        if let Some(drop) = hr_drop.filter(|&d| d >= 3.0) {
            signals.push(format!("HR dropped {:.0} bpm below daytime baseline", drop));
        } else if let Some(low) = hr_min {
            signals.push(format!("Lowest HR {:.0} bpm", low));
        }
        raw_candidates.push((s, e, NapSource::RingSleepSignal, 88.0, signals, hr_drop));
    }

    // ── 4. Tier 2: Continuous 24/7 daytime stillness + physiological detector ─
    let excluded: Vec<(f64, f64)> = inputs
        .night_windows
        .iter()
        .copied()
        .chain(tier1_windows.iter().copied())
        .collect();

    let still_minutes: Vec<i64> = bins
        .iter()
        .filter_map(|(&m, b)| {
            let s = m as f64 * 60.0;
            let e = s + 60.0;
            if overlaps_any(s, e, &excluded) {
                return None;
            }
            b.is_still().then_some(m)
        })
        .collect();

    // Segment contiguous still minutes, bridging brief <= MAX_BRIDGE_GAP_MIN shifts.
    let mut still_runs: Vec<(i64, i64)> = Vec::new();
    for m in still_minutes {
        match still_runs.last_mut() {
            Some(last) if m == last.1 + 1 => last.1 = m,
            Some(last) if m > last.1 + 1 && m - last.1 - 1 <= MAX_BRIDGE_GAP_MIN => {
                let bridge_ok = ((last.1 + 1)..m).all(|gm| {
                    let gs = gm as f64 * 60.0;
                    !overlaps_any(gs, gs + 60.0, &excluded)
                        && bins.get(&gm).map_or(false, MinuteBin::is_bridgeable)
                });
                if bridge_ok {
                    last.1 = m;
                } else {
                    still_runs.push((m, m));
                }
            }
            _ => still_runs.push((m, m)),
        }
    }

    for (m_start, m_end) in still_runs {
        let start_unix = m_start as f64 * 60.0;
        let end_unix = (m_end + 1) as f64 * 60.0;
        let dur_s = end_unix - start_unix;
        if dur_s < MIN_NAP_S || dur_s >= MAX_NAP_S {
            continue;
        }
        if !separated_from_nights(start_unix, end_unix, inputs.night_windows, &bins) {
            continue;
        }

        let total_mins = (m_end - m_start + 1).max(1) as usize;
        let (hr_med, hr_min, hrv_med, hr_min_bins, slots_5m) =
            window_physiology(start_unix, end_unix);

        // Hard non-wear killer: require genuine pulse measurements inside the window.
        let pulse_frac = hr_min_bins as f64 / total_mins as f64;
        let has_pulse = hr_min_bins >= MIN_PULSE_SAMPLES
            && (pulse_frac >= MIN_PULSE_MINUTE_FRAC || slots_5m >= MIN_PULSE_SLOTS_5M);
        if !has_pulse {
            continue;
        }
        let (Some(nap_hr), Some(nap_hr_low)) = (hr_med, hr_min) else {
            continue;
        };

        let wake_day = local_day_of(end_unix, inputs.tz);
        let nocturnal_rhr =
            causal_median_from_map(inputs.nocturnal_rhr_by_day, wake_day, RHR_BASELINE_DAYS, true);

        // Compute daytime sedentary HR baseline excluding THIS candidate window so a long
        // nap on a sparse day doesn't pull down its own baseline.
        let day_hr_base = {
            let start_day = wake_day - DAYTIME_HR_BASELINE_DAYS;
            let mut prior: Vec<f64> = Vec::new();
            for (_, dv) in sedentary_hr_by_day.range(start_day..wake_day) {
                prior.extend_from_slice(dv);
            }
            if prior.len() >= 6 {
                median(&prior)
            } else {
                // Same-day awake sedentary minutes strictly outside this candidate
                for (&um, b) in &bins {
                    let t = um as f64 * 60.0 + 30.0;
                    if local_day_of(t, inputs.tz) != wake_day {
                        continue;
                    }
                    if t >= start_unix && t <= end_unix {
                        continue;
                    }
                    if overlaps_any(t - 30.0, t + 30.0, &excluded) || b.is_off_finger() {
                        continue;
                    }
                    if b.met().map_or(true, |m| (OFF_FINGER_MET_FLOOR..=1.50).contains(&m)) {
                        if let Some(med) = median(&b.hr_vals) {
                            prior.push(med);
                        }
                    }
                }
                (prior.len() >= 4).then(|| median(&prior)).flatten()
            }
        };
        let day_hrv_base =
            causal_median_from_vecs(&sedentary_hrv_by_day, wake_day, DAYTIME_HRV_BASELINE_DAYS);

        // Hard physiological gate separating real sleep from quiet awake sitting/TV.
        if let Some(base) = day_hr_base {
            if nap_hr > base + 2.0 {
                continue;
            }
        }
        if let Some(rhr) = nocturnal_rhr {
            if nap_hr > rhr + 18.0 {
                continue;
            }
        }

        let hr_drop = day_hr_base.map(|base| base - nap_hr);
        let hr_drop_pct = day_hr_base.map(|base| if base > 0.0 { (base - nap_hr) / base } else { 0.0 });
        let above_rhr = nocturnal_rhr.map(|rhr| nap_hr_low - rhr);

        let hr_drop_ok = hr_drop.map_or(false, |d| d >= 3.0)
            || hr_drop_pct.map_or(false, |p| p >= 0.05);
        let near_rhr_ok = above_rhr.map_or(false, |a| a <= 10.0);

        // At least one physiological sleep signature must fire (never stillness alone).
        if !hr_drop_ok && !near_rhr_ok {
            continue;
        }

        // Confidence scoring (0..=100)
        let mut conf = 0.0;
        let mut signals: Vec<String> = Vec::new();
        let dur_min = (dur_s / 60.0).round() as i64;

        let ultra_still_mins = (m_start..=m_end)
            .filter(|m| bins.get(m).map_or(false, MinuteBin::is_ultra_still))
            .count();
        let ultra_frac = ultra_still_mins as f64 / total_mins as f64;
        conf += (ultra_frac * 20.0).clamp(0.0, 20.0);
        signals.push(format!("Still for {dur_min} min"));

        // HR drop below daytime sedentary baseline (0..=40 pts)
        if let Some(drop) = hr_drop {
            let pts = ((drop - 1.0) / 8.0 * 40.0).clamp(0.0, 40.0);
            conf += pts;
            if drop >= 3.0 {
                signals.push(format!("HR dropped {:.0} bpm below daytime baseline", drop));
            }
        } else if near_rhr_ok {
            // Without daytime HR baseline yet, scale resting-HR proximity up slightly.
            conf += 15.0;
        }

        // Proximity to personal nocturnal resting HR (0..=25 pts)
        if let (Some(above), Some(rhr)) = (above_rhr, nocturnal_rhr) {
            let pts = ((15.0 - above) / 11.0 * 25.0).clamp(0.0, 25.0);
            conf += pts;
            if above <= 10.0 {
                signals.push(format!(
                    "Lowest HR {:.0} bpm (near resting {:.0} bpm)",
                    nap_hr_low, rhr
                ));
            }
        } else if hr_drop_ok {
            conf += 10.0;
        }

        // Parasympathetic HRV shift (0..=15 pts, or penalty if sharply suppressed)
        if let (Some(nap_hrv), Some(base_hrv)) = (hrv_med, day_hrv_base) {
            if base_hrv > 0.0 {
                let ratio = nap_hrv / base_hrv;
                if ratio >= 1.08 {
                    let pts = ((ratio - 1.0) / 0.35 * 15.0).clamp(4.0, 15.0);
                    conf += pts;
                    signals.push(format!("HRV elevated ({:.0} ms)", nap_hrv));
                } else if ratio >= 0.90 {
                    conf += 6.0;
                } else if ratio < 0.70 {
                    conf -= 15.0;
                }
            }
        } else {
            // Neutral baseline when HRV wasn't sampled during the nap
            conf += 6.0;
        }

        let conf = conf.clamp(0.0, 100.0);
        if conf < MIN_CONFIDENCE {
            continue;
        }
        raw_candidates.push((
            start_unix,
            end_unix,
            NapSource::DaytimeAuto,
            conf,
            signals,
            hr_drop.filter(|&d| d > 0.0),
        ));
    }

    // ── 5. Sort, build DetectedNap records, and apply persisted decisions ────
    raw_candidates.sort_by(|a, b| a.0.total_cmp(&b.0));

    let mut naps: Vec<DetectedNap> = Vec::new();
    for (raw_start, raw_end, source, conf, signals, hr_drop) in raw_candidates {
        let wake_day_raw = local_day_of(raw_end, inputs.tz);
        let (y, mo, dd) = civil(wake_day_raw);
        let wake_ymd_raw = format!("{y:04}-{mo:02}-{dd:02}");
        let prefix = match source {
            NapSource::RingSleepSignal => "ring",
            NapSource::DaytimeAuto => "auto",
        };
        let default_id = format!("{prefix}:{wake_ymd_raw}:{}", bucket_5m(raw_start));

        let (id, status, start_unix, end_unix) =
            match match_decision(&default_id, raw_start, raw_end, inputs.decisions) {
                Some((matched_id, dec)) => (
                    matched_id.to_string(),
                    dec.status,
                    dec.start_unix.map_or(raw_start, |s| s as f64),
                    dec.end_unix.map_or(raw_end, |e| e as f64),
                ),
                None => (default_id, NapStatus::Pending, raw_start, raw_end),
            };

        let dur_s = (end_unix - start_unix).max(0.0);
        if dur_s < MIN_NAP_S || dur_s > MAX_NAP_S {
            continue;
        }

        let wake_day = local_day_of(end_unix, inputs.tz);
        let wake_ymd = ymd_label(end_unix, inputs.tz);
        let (hr_avg, hr_min, hrv_ms, _, _) = window_physiology(start_unix, end_unix);
        let asleep_min = conservative_asleep_min(start_unix, end_unix, inputs.sleep_state_samples);

        naps.push(DetectedNap {
            id,
            wake_day,
            wake_ymd,
            date: date_label(start_unix, inputs.tz),
            start_unix,
            end_unix,
            start: hm(start_unix, inputs.tz),
            end: hm(end_unix, inputs.tz),
            duration_min: (dur_s / 60.0).round(),
            asleep_min,
            source,
            status,
            confidence_pct: conf,
            confidence_tier: if conf >= HIGH_CONFIDENCE {
                "high"
            } else {
                "medium"
            },
            hr_avg,
            hr_min,
            hr_drop_bpm: hr_drop,
            hrv_ms,
            staged: false,
            deep_pct: None,
            light_pct: None,
            rem_pct: None,
            wake_pct: None,
            stages_5min: None,
            signals,
            estimated_sleep_score_delta: None,
        });
    }

    naps
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAY_0: i64 = 20_500; // 2026-02-16
    const BASE_UNIX: f64 = (DAY_0 * 86_400) as f64;

    fn add_sedentary_day(
        met: &mut BTreeMap<i64, (f64, u32)>,
        motion: &mut Vec<(f64, f64)>,
        hr: &mut Vec<(f64, f64)>,
        hrv: &mut Vec<(f64, f64)>,
        day_offset: i64,
        awake_hr: f64,
        awake_hrv: f64,
    ) {
        let day_start = BASE_UNIX + day_offset as f64 * 86_400.0;
        // 09:00–12:00 awake sedentary desk work
        for m in (9 * 60)..(12 * 60) {
            let t = day_start + m as f64 * 60.0;
            let utc_m = (t / 60.0).floor() as i64;
            met.insert(utc_m, (1.25, 1));
            motion.push((t + 15.0, 6.0));
            motion.push((t + 45.0, 5.0));
            if m % 5 == 0 {
                hr.push((t + 30.0, awake_hr));
                hrv.push((t + 30.0, awake_hrv));
            }
        }
    }

    #[test]
    fn rejects_ring_off_non_wear_with_zero_pulse_or_low_met() {
        let mut met = BTreeMap::new();
        let mut motion = Vec::new();
        let mut hr = Vec::new();
        let mut hrv = Vec::new();
        let mut rhr = BTreeMap::new();
        rhr.insert(DAY_0, 50.0);
        add_sedentary_day(&mut met, &mut motion, &mut hr, &mut hrv, 0, 72.0, 40.0);

        // Case A: 45 min off-finger (MET = 0.0, motion = 0, no HR)
        for m in (14 * 60)..(14 * 60 + 45) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (0.0, 1));
            motion.push((t + 15.0, 0.0));
            motion.push((t + 45.0, 0.0));
        }
        // Case B: 45 min stillness with worn-like MET=0.95 but ZERO pulse beats
        for m in (16 * 60)..(16 * 60 + 45) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (0.95, 1));
            motion.push((t + 15.0, 0.0));
            motion.push((t + 45.0, 0.0));
        }

        let naps = detect(&Inputs {
            tz: 0.0,
            night_windows: &[(BASE_UNIX - 3600.0, BASE_UNIX + 7.0 * 3600.0)],
            ring_sleep_runs: &[],
            sleep_state_samples: &[],
            sleep_support_times: &[],
            met_by_utc_min: &met,
            motion_samples: &motion,
            hr_samples: &hr,
            hrv_samples: &hrv,
            temp_samples: &[],
            nocturnal_rhr_by_day: &rhr,
            decisions: &HashMap::new(),
        });
        assert!(naps.is_empty(), "non-wear/no-pulse stillness must never trigger a nap");
    }

    #[test]
    fn rejects_quiet_awake_sitting_when_hr_stays_at_daytime_baseline() {
        let mut met = BTreeMap::new();
        let mut motion = Vec::new();
        let mut hr = Vec::new();
        let mut hrv = Vec::new();
        let mut rhr = BTreeMap::new();
        rhr.insert(DAY_0, 50.0);
        add_sedentary_day(&mut met, &mut motion, &mut hr, &mut hrv, 0, 72.0, 42.0);

        // 50 min watching TV very still, but HR stays 73 bpm (awake, far above 50 bpm RHR)
        for m in (14 * 60)..(14 * 60 + 50) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (0.98, 1));
            motion.push((t + 15.0, 0.5));
            motion.push((t + 45.0, 0.5));
            if m % 5 == 0 {
                hr.push((t + 30.0, 73.0));
                hrv.push((t + 30.0, 40.0));
            }
        }

        let naps = detect(&Inputs {
            tz: 0.0,
            night_windows: &[(BASE_UNIX - 3600.0, BASE_UNIX + 7.0 * 3600.0)],
            ring_sleep_runs: &[],
            sleep_state_samples: &[],
            sleep_support_times: &[],
            met_by_utc_min: &met,
            motion_samples: &motion,
            hr_samples: &hr,
            hrv_samples: &hrv,
            temp_samples: &[],
            nocturnal_rhr_by_day: &rhr,
            decisions: &HashMap::new(),
        });
        assert!(naps.is_empty(), "quiet awake TV sitting with normal awake HR must be rejected");
    }

    #[test]
    fn detects_true_daytime_nap_as_pending_with_physiological_signals() {
        let mut met = BTreeMap::new();
        let mut motion = Vec::new();
        let mut hr = Vec::new();
        let mut hrv = Vec::new();
        let mut rhr = BTreeMap::new();
        rhr.insert(DAY_0, 50.0);
        add_sedentary_day(&mut met, &mut motion, &mut hr, &mut hrv, 0, 72.0, 42.0);

        // 45-min afternoon nap: 14:00–14:45, still, HR drops to 55 bpm, HRV rises to 60 ms
        for m in (14 * 60)..(14 * 60 + 45) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (0.93, 1));
            motion.push((t + 15.0, 0.0));
            motion.push((t + 45.0, 0.0));
            if m % 5 == 0 {
                hr.push((t + 30.0, 55.0));
                hrv.push((t + 30.0, 60.0));
            }
        }

        let naps = detect(&Inputs {
            tz: 0.0,
            night_windows: &[(BASE_UNIX - 3600.0, BASE_UNIX + 7.0 * 3600.0)],
            ring_sleep_runs: &[],
            sleep_state_samples: &[],
            sleep_support_times: &[],
            met_by_utc_min: &met,
            motion_samples: &motion,
            hr_samples: &hr,
            hrv_samples: &hrv,
            temp_samples: &[],
            nocturnal_rhr_by_day: &rhr,
            decisions: &HashMap::new(),
        });

        assert_eq!(naps.len(), 1);
        let n = &naps[0];
        assert_eq!(n.source, NapSource::DaytimeAuto);
        assert_eq!(n.status, NapStatus::Pending);
        assert_eq!(n.duration_min, 45.0);
        assert_eq!(n.asleep_min, 42.0);
        assert!(n.confidence_pct >= HIGH_CONFIDENCE);
        assert_eq!(n.confidence_tier, "high");
        assert!(n.signals.iter().any(|s| s.contains("HR dropped")));
    }

    #[test]
    fn excludes_stillness_adjacent_to_night_without_active_waking() {
        let mut met = BTreeMap::new();
        let mut motion = Vec::new();
        let mut hr = Vec::new();
        let mut hrv = Vec::new();
        let mut rhr = BTreeMap::new();
        rhr.insert(DAY_0, 50.0);
        add_sedentary_day(&mut met, &mut motion, &mut hr, &mut hrv, 0, 72.0, 42.0);

        // Main night ends at 07:00; wearer snoozes still 07:10–07:45 with no active movement in between.
        for m in (7 * 60)..(7 * 60 + 10) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (1.15, 1));
            motion.push((t + 30.0, 2.0));
        }
        for m in (7 * 60 + 10)..(7 * 60 + 45) {
            let t = BASE_UNIX + m as f64 * 60.0;
            met.insert((t / 60.0).floor() as i64, (0.93, 1));
            motion.push((t + 30.0, 0.0));
            if m % 5 == 0 {
                hr.push((t + 30.0, 54.0));
                hrv.push((t + 30.0, 58.0));
            }
        }

        let naps = detect(&Inputs {
            tz: 0.0,
            night_windows: &[(BASE_UNIX - 3600.0, BASE_UNIX + 7.0 * 3600.0)],
            ring_sleep_runs: &[],
            sleep_state_samples: &[],
            sleep_support_times: &[],
            met_by_utc_min: &met,
            motion_samples: &motion,
            hr_samples: &hr,
            hrv_samples: &hrv,
            temp_samples: &[],
            nocturnal_rhr_by_day: &rhr,
            decisions: &HashMap::new(),
        });
        assert!(naps.is_empty(), "morning snooze adjacent to main night must not be flagged as nap");
    }

    #[test]
    fn tier1_recovers_short_ring_sleep_signal_outside_nights() {
        let nap_s = BASE_UNIX + 14.0 * 3600.0;
        let mut sleep_state = Vec::new();
        let mut support = Vec::new();
        for i in 0..70 {
            let t = nap_s + i as f64 * 30.0; // 35 minutes
            sleep_state.push((t, 1));
            support.push(t);
        }

        let naps = detect(&Inputs {
            tz: 0.0,
            night_windows: &[(BASE_UNIX - 3600.0, BASE_UNIX + 7.0 * 3600.0)],
            ring_sleep_runs: &[],
            sleep_state_samples: &sleep_state,
            sleep_support_times: &support,
            met_by_utc_min: &BTreeMap::new(),
            motion_samples: &[],
            hr_samples: &[],
            hrv_samples: &[],
            temp_samples: &[],
            nocturnal_rhr_by_day: &BTreeMap::new(),
            decisions: &HashMap::new(),
        });

        assert_eq!(naps.len(), 1);
        assert_eq!(naps[0].source, NapSource::RingSleepSignal);
        assert_eq!(naps[0].status, NapStatus::Pending);
        assert!((naps[0].duration_min - 35.0).abs() <= 1.0);
    }

    #[test]
    fn decisions_persist_match_with_overlap_and_reset_cleanly() {
        let dir = std::env::temp_dir().join(format!(
            "open_health_nap_dec_{}",
            std::process::id()
        ));
        let _ = std::fs::create_dir_all(&dir);
        let db = dir.join("oura.db");
        let _ = std::fs::remove_file(nap_decisions_path(&db));

        let s = (BASE_UNIX + 14.0 * 3600.0) as i64;
        let e = s + 45 * 60;
        write_nap_decision(&db, "auto:2026-02-16:old", "confirm", Some(s), Some(e)).unwrap();
        let loaded = read_nap_decisions(&db);
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded["auto:2026-02-16:old"].status, NapStatus::Confirmed);

        // Candidate shifted by +3 minutes still matches via >=50% overlap!
        let m = match_decision(
            "auto:2026-02-16:new",
            (s + 180) as f64,
            (e + 180) as f64,
            &loaded,
        );
        assert!(m.is_some());
        assert_eq!(m.unwrap().1.status, NapStatus::Confirmed);

        write_nap_decision(&db, "auto:2026-02-16:old", "reset", None, None).unwrap();
        assert!(read_nap_decisions(&db).is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
