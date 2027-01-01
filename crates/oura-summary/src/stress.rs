//! Open, on-device **Daytime Stress** and **Resilience** — pure Rust, zero proprietary models.
//!
//! ## Daytime Stress
//!
//! Measures daytime physiological arousal from **awake, sedentary HRV (RMSSD)** relative to the
//! wearer's own baseline:
//!
//! 1. **Streams**:
//!    - Primary: `hrv_event` (`0x5d`) 5-minute RMSSD averages.
//!    - Secondary fallback: `green_ibi_quality_event` (`0x80`) firmware-accepted beats
//!      (`quality == 1`), converted to 5-minute RMSSD only for 5-minute slots not already
//!      covered by `0x5d`, with strict consecutive-beat and ectopic/motion-artifact filtering
//!      (`300..=2000 ms`, beat gap `<= 2.2 s`, `|ΔIBI| <= 250 ms`, `>= 12` clean pairs).
//! 2. **Gating**:
//!    - Excludes any timestamp inside a recorded sleep window (main sleeps and naps).
//!    - Excludes non-sedentary 5-minute slots where mean MET from `activity_information`
//!      exceeds `1.8` MET (active movement suppresses HRV mechanically and is not mental stress).
//! 3. **Baseline & Zones**:
//!    - Personal daytime HRV baseline = trailing 30-day median of sedentary awake HRV
//!      (requires at least [`MIN_DAYTIME_BASELINE_SAMPLES`]; falls back to the nocturnal HRV
//!      baseline when daytime history is sparse).
//!    - Deviation from baseline (`raw_stress = baseline - hrv_ms`) is mapped through a
//!      baseline-proportional dead-zone and saturation curve onto `0..=100`:
//!      - `0..=25`   → **Restored** (`0`)
//!      - `25<..=50` → **Relaxed** (`1`)
//!      - `50<..<75` → **Engaged** (`2`)
//!      - `75..=100` → **Stressed** (`3`)
//!
//! ## Resilience (14-day rolling window)
//!
//! Tracks capacity to absorb and recover from daily strain by combining two axes over the
//! trailing 14 days (recency-weighted, requiring at least [`MIN_RESILIENCE_DAYS`] valid nights):
//!
//! 1. **Daytime stress load & restoration** (`45%` when at least [`MIN_DAYTIME_RESILIENCE_DAYS`]
//!    valid daytime stress days exist in the window): balance of restored vs. stressed minutes.
//! 2. **Nighttime recovery** (`55%`, or `100%` in provisional mode before daytime HRV accrues):
//!    overnight HRV and lowest resting HR against the wearer's 60-day baseline, plus sleep
//!    quality and 14-day sleep debt.
//!
//! Outputs a `0..=100` score, Tracen letter grade (`S`/`A`/`B`/`C`), human-readable tier
//! (`Limited`, `Adequate`, `Solid`, `Strong`, `Exceptional`), axis notes, and a 14-day trend.

use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::readiness::{grade, Morning};
use crate::sleep_score::curve;

/// Maximum MET (mean over a 5-minute window) that still counts as sedentary for daytime stress.
pub const SEDENTARY_MET_MAX: f64 = 1.8;

/// Minutes represented by one 5-minute HRV window.
pub const SAMPLE_MINUTES: u32 = 5;

/// Minimum plausible RMSSD (ms) for a 5-minute HRV reading.
const MIN_RMSSD_MS: f64 = 5.0;
/// Maximum plausible RMSSD (ms) for a 5-minute HRV reading.
const MAX_RMSSD_MS: f64 = 300.0;

/// Physiologically plausible IBI range (ms) for beat-derived fallback RMSSD (30–200 bpm).
const MIN_IBI_MS: f64 = 300.0;
const MAX_IBI_MS: f64 = 2000.0;
/// Maximum gap (s) between consecutive accepted beats to form a valid successive difference.
const MAX_CONSECUTIVE_BEAT_GAP_S: f64 = 2.2;
/// Maximum beat-to-beat difference (ms) before treating a jump as ectopic/motion artifact.
const MAX_ARTIFACT_DIFF_MS: f64 = 250.0;
/// Minimum accepted beats in a 5-minute green-IBI window.
const MIN_GREEN_BEATS_PER_WINDOW: usize = 15;
/// Minimum clean successive beat pairs in a 5-minute green-IBI window.
const MIN_GREEN_PAIRS_PER_WINDOW: usize = 12;

/// Minimum sedentary awake HRV samples before using daytime median as baseline (30 min).
pub const MIN_DAYTIME_BASELINE_SAMPLES: usize = 6;
/// Minimum sedentary awake samples for a day to count as a complete daytime stress day (30 min).
pub const MIN_VALID_DAY_SAMPLES: usize = 6;
/// Number of calendar days kept in `stress.daily`.
const STRESS_HISTORY_DAYS: i64 = 30;
/// Trailing days used to compute rolling personal daytime/nocturnal HRV baselines.
const BASELINE_WINDOW_DAYS: i64 = 30;

/// Trailing window for Resilience.
pub const RESILIENCE_WINDOW_DAYS: i64 = 14;
/// Minimum valid nights in the trailing 14 days before Resilience becomes available.
pub const MIN_RESILIENCE_DAYS: usize = 5;
/// Minimum valid daytime stress days in the trailing 14 days to include the daytime axis.
pub const MIN_DAYTIME_RESILIENCE_DAYS: usize = 3;
/// Window for overnight HRV/RHR personal baselines in Resilience.
const NIGHT_BASELINE_WINDOW_DAYS: i64 = 60;

/// Source of a daytime 5-minute HRV sample.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HrvSource {
    HrvEvent,
    GreenIbi,
}

/// Physiological daytime stress zone.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum StressZone {
    Restored = 0,
    Relaxed = 1,
    Engaged = 2,
    Stressed = 3,
}

impl StressZone {
    pub fn code(self) -> u8 {
        self as u8
    }

    pub fn name(self) -> &'static str {
        match self {
            StressZone::Restored => "restored",
            StressZone::Relaxed => "relaxed",
            StressZone::Engaged => "engaged",
            StressZone::Stressed => "stressed",
        }
    }
}

/// Raw inputs collected during `build_summary` for Daytime Stress and Resilience.
pub struct Inputs<'a> {
    /// Timezone offset in hours from UTC.
    pub tz: f64,
    /// All dated sleep windows `(start_unix, end_unix)` (main sleeps and naps).
    pub sleep_windows: &'a [(f64, f64)],
    /// Dated `hrv_event` (`0x5d`) samples `(unix_s, rmssd_ms)`.
    pub hrv_samples: &'a [(f64, f64)],
    /// Dated quality-accepted `green_ibi_quality_event` (`0x80`) beats `(midpoint_unix_s, ibi_ms)`.
    pub green_beats: &'a [(f64, f64)],
    /// Raw MET per UTC minute (`(unix_s / 60.0).floor() as i64` -> `(sum_met, count)`).
    pub met_by_utc_min: &'a BTreeMap<i64, (f64, u32)>,
    /// Main sleeps keyed by local wake day (days since 1970).
    pub mornings: &'a BTreeMap<i64, Morning>,
    /// 14-day sleep debt in minutes on a given wake day, if known.
    pub debt_min: &'a dyn Fn(i64) -> Option<f64>,
    /// Optional Rest Mode schedule: excludes rest days from daytime/nocturnal baselines.
    pub rest_schedule: Option<&'a crate::rest_mode::RestSchedule>,
}

/// Computed Daytime Stress + Resilience payloads ready for `build_summary()`.
pub struct Outputs {
    pub stress: Value,
    pub resilience: Value,
    pub has_daytime_data: bool,
    pub resilience_available: bool,
}

/// Internal per-day summary kept for both JSON output and Resilience aggregation.
#[derive(Clone, Debug)]
struct DayStress {
    day_idx: i64,
    date: String,
    stressed_min: u32,
    engaged_min: u32,
    relaxed_min: u32,
    restored_min: u32,
    valid_samples: usize,
    rejected_active_samples: usize,
    mean_hrv_ms: f64,
    baseline_hrv_ms: f64,
    baseline_source: &'static str,
    source: &'static str,
    status: &'static str,
    /// `[unix_s, intensity, zone_code]`
    samples: Vec<[f64; 3]>,
}

#[derive(Clone, Debug)]
struct DaytimeAxis {
    score: f64,
    valid_days: usize,
    avg_stressed_min: f64,
    avg_restored_min: f64,
    note: String,
}

#[derive(Clone, Debug)]
struct NighttimeAxis {
    score: f64,
    valid_nights: usize,
    avg_hrv_ms: Option<f64>,
    avg_rhr_bpm: Option<f64>,
    avg_sleep_score: Option<f64>,
    note: String,
}

/// Map a 0–100 Resilience score to a human-readable tier.
pub fn resilience_level(score: f64) -> &'static str {
    match score.round() {
        s if s >= 90.0 => "Exceptional",
        s if s >= 80.0 => "Strong",
        s if s >= 68.0 => "Solid",
        s if s >= 52.0 => "Adequate",
        _ => "Limited",
    }
}

/// Classify a single sedentary awake HRV reading against the personal daytime baseline and
/// reference HRV scale (normally the nocturnal HRV baseline).
///
/// Returns `(intensity, zone)` where `intensity` is in `0.0..=100.0`:
/// - `0..=25`   → `Restored`
/// - `25<..=50` → `Relaxed`
/// - `50<..<75` → `Engaged`
/// - `75..=100` → `Stressed`
pub fn classify_sample(hrv_ms: f64, daytime_baseline_ms: f64, ref_hrv_ms: f64) -> (f64, StressZone) {
    let ref_hrv = ref_hrv_ms.clamp(15.0, 150.0);
    // Dead-zone half-width scales gently with baseline HRV (~2..5 ms) so tiny beat-to-beat
    // jitter near baseline does not whip between Relaxed and Engaged.
    let dead_zone = (0.06 * ref_hrv).clamp(2.0, 5.0);
    // Zone threshold (~18% of baseline, clamped 4..14 ms) separates mild fluctuations
    // (Relaxed/Engaged) from clear physiological Stress or Restoration.
    let zone_thresh = (0.18 * ref_hrv).clamp(4.0, 14.0).max(dead_zone + 1.5);
    // Saturation deviation (~45% of baseline, clamped 12..45 ms) bounds the 0..100 scale.
    let sat_ms = (0.45 * ref_hrv).clamp(12.0, 45.0).max(zone_thresh + 4.0);

    // Positive raw_stress means HRV is suppressed below personal baseline.
    let raw_stress = daytime_baseline_ms - hrv_ms;
    let intensity = curve(
        raw_stress,
        &[
            (-sat_ms, 0.0),
            (-zone_thresh, 25.0),
            (-dead_zone, 42.0),
            (0.0, 50.0),
            (dead_zone, 58.0),
            (zone_thresh, 75.0),
            (sat_ms, 100.0),
        ],
    );
    let intensity = (intensity * 10.0).round() / 10.0;
    let zone = if intensity >= 75.0 {
        StressZone::Stressed
    } else if intensity > 50.0 {
        StressZone::Engaged
    } else if intensity > 25.0 {
        StressZone::Relaxed
    } else {
        StressZone::Restored
    };
    (intensity, zone)
}

/// Extract timestamped quality-accepted beats `(midpoint_unix_s, ibi_ms)` from a decoded
/// `green_ibi_quality_event` (`0x80`) packet, walking backwards from the event's timestamp.
pub fn extract_green_beats(event_unix_s: f64, decoded: &Value, out: &mut Vec<(f64, f64)>) {
    let Some(ibis) = decoded["ibi_ms"].as_array() else {
        return;
    };
    let Some(qualities) = decoded["quality"].as_array() else {
        return;
    };
    let mut end_s = event_unix_s;
    for (idx, ibi_val) in ibis.iter().enumerate().rev() {
        let Some(ms) = ibi_val.as_f64() else {
            continue;
        };
        if !ms.is_finite() || ms <= 0.0 {
            continue;
        }
        let start_s = end_s - ms / 1000.0;
        let accepted = qualities
            .get(idx)
            .and_then(Value::as_f64)
            .map(|q| (q - 1.0).abs() < 1e-6)
            .unwrap_or(false);
        if accepted && (MIN_IBI_MS..=MAX_IBI_MS).contains(&ms) {
            out.push(((start_s + end_s) / 2.0, ms));
        }
        end_s = start_s;
    }
}

/// Convert raw quality-accepted green-LED beats into clean 5-minute RMSSD estimates
/// (`slot_idx -> (center_unix_s, rmssd_ms)`), rejecting motion/ectopic artifacts and
/// non-consecutive gaps.
fn green_ibi_5min_rmssd(beats: &[(f64, f64)]) -> BTreeMap<i64, (f64, f64)> {
    if beats.len() < MIN_GREEN_BEATS_PER_WINDOW {
        return BTreeMap::new();
    }
    let mut sorted = beats.to_vec();
    sorted.sort_by(|a, b| a.0.total_cmp(&b.0));
    sorted.dedup_by(|b, a| (b.0 - a.0).abs() < 1e-3);

    let mut by_slot: BTreeMap<i64, Vec<(f64, f64)>> = BTreeMap::new();
    for (t, ibi) in sorted {
        let slot = (t / 300.0).floor() as i64;
        by_slot.entry(slot).or_default().push((t, ibi));
    }

    let mut out = BTreeMap::new();
    for (slot, window) in by_slot {
        if window.len() < MIN_GREEN_BEATS_PER_WINDOW {
            continue;
        }
        let mut sq_sum = 0.0;
        let mut pairs = 0usize;
        for w in window.windows(2) {
            let dt = w[1].0 - w[0].0;
            if dt <= 0.0 || dt > MAX_CONSECUTIVE_BEAT_GAP_S {
                continue;
            }
            let diff = w[1].1 - w[0].1;
            if diff.abs() > MAX_ARTIFACT_DIFF_MS {
                continue;
            }
            sq_sum += diff * diff;
            pairs += 1;
        }
        if pairs < MIN_GREEN_PAIRS_PER_WINDOW {
            continue;
        }
        let rmssd = (sq_sum / pairs as f64).sqrt();
        if (MIN_RMSSD_MS..=MAX_RMSSD_MS).contains(&rmssd) {
            let center_unix = (slot * 300 + 150) as f64;
            out.insert(slot, (center_unix, rmssd));
        }
    }
    out
}

fn is_asleep(unix_s: f64, sleep_windows: &[(f64, f64)]) -> bool {
    sleep_windows
        .iter()
        .any(|&(s, e)| unix_s >= s && unix_s <= e)
}

/// Mean MET over the 5-minute slot `slot` (UTC 300 s bucket), or `None` when no MET
/// readings exist in that window.
fn slot_mean_met(slot: i64, met_by_utc_min: &BTreeMap<i64, (f64, u32)>) -> Option<f64> {
    let start_min = slot * 5;
    let mut sum = 0.0;
    let mut cnt = 0u32;
    for m in start_min..start_min + 5 {
        if let Some(&(s, c)) = met_by_utc_min.get(&m) {
            sum += s;
            cnt += c;
        }
    }
    (cnt > 0).then(|| sum / cnt as f64)
}

fn local_day_idx(unix_s: f64, offset_s: i64) -> i64 {
    ((unix_s + offset_s as f64) / 86_400.0).floor() as i64
}

fn format_day(day_idx: i64) -> String {
    let (y, m, d) = crate::civil(day_idx);
    format!("{y:04}-{m:02}-{d:02}")
}

fn average(values: &[f64]) -> Option<f64> {
    (!values.is_empty()).then(|| values.iter().sum::<f64>() / values.len() as f64)
}

fn mean_sd(values: &[f64], floor: f64) -> Option<(f64, f64)> {
    if values.len() < MIN_RESILIENCE_DAYS {
        return None;
    }
    let mean = average(values)?;
    let var = values.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / values.len() as f64;
    Some((mean, var.sqrt().max(floor)))
}

fn recency_weight(day: i64, window_start: i64) -> f64 {
    let age = (day - window_start).clamp(0, RESILIENCE_WINDOW_DAYS - 1) as f64;
    0.5 + 0.5 * (age / (RESILIENCE_WINDOW_DAYS - 1) as f64)
}

fn day_status(stressed: u32, engaged: u32, relaxed: u32, restored: u32, valid: usize) -> &'static str {
    if valid == 0 {
        return "no_data";
    }
    if valid < MIN_VALID_DAY_SAMPLES {
        return "insufficient";
    }
    if restored >= stressed + 30 {
        "restored"
    } else if stressed >= restored + 30 && stressed >= 45 {
        "stressed"
    } else if engaged + stressed > relaxed + restored {
        "engaged"
    } else {
        "balanced"
    }
}

/// Compute both Daytime Stress (daily breakdown + timeline samples) and 14-day Resilience.
pub fn build(inputs: &Inputs) -> Outputs {
    let offset_s = crate::offset_seconds(inputs.tz);

    // 1. Collect primary 5-min HRV slots from `hrv_event` (0x5d), split into nocturnal vs awake.
    let mut primary_slots: BTreeMap<i64, (f64, f64, u32)> = BTreeMap::new(); // slot -> (unix_sum, rmssd_sum, count)
    let mut nocturnal_hrv_by_day: BTreeMap<i64, Vec<f64>> = BTreeMap::new();

    for &(unix_s, rmssd) in inputs.hrv_samples {
        if !unix_s.is_finite() || !(MIN_RMSSD_MS..=MAX_RMSSD_MS).contains(&rmssd) {
            continue;
        }
        if is_asleep(unix_s, inputs.sleep_windows) {
            let d = local_day_idx(unix_s, offset_s);
            nocturnal_hrv_by_day.entry(d).or_default().push(rmssd);
            continue;
        }
        let slot = (unix_s / 300.0).floor() as i64;
        let entry = primary_slots.entry(slot).or_insert((0.0, 0.0, 0));
        entry.0 += unix_s;
        entry.1 += rmssd;
        entry.2 += 1;
    }

    let is_rest = |day: i64| inputs.rest_schedule.is_some_and(|s| s.is_rest_day(day));

    // Also include per-night HRV means from `mornings` for nocturnal baseline when `hrv_samples`
    // is absent or already summarized in `mornings`. Rest Mode nights are excluded so illness or
    // travel does not distort the wearer's baseline.
    let nocturnal_baseline_on = |day: i64| -> Option<f64> {
        let from_mornings: Vec<f64> = inputs
            .mornings
            .range(day - BASELINE_WINDOW_DAYS + 1..=day)
            .filter(|(&d, _)| !is_rest(d))
            .filter_map(|(_, m)| m.hrv_ms)
            .filter(|v| (MIN_RMSSD_MS..=MAX_RMSSD_MS).contains(v))
            .collect();
        if !from_mornings.is_empty() {
            return crate::median_of(&from_mornings);
        }
        let from_samples: Vec<f64> = nocturnal_hrv_by_day
            .range(day - BASELINE_WINDOW_DAYS + 1..=day)
            .filter(|(&d, _)| !is_rest(d))
            .flat_map(|(_, vals)| vals.iter().copied())
            .collect();
        if !from_samples.is_empty() {
            return crate::median_of(&from_samples);
        }
        let all_mornings: Vec<f64> = inputs
            .mornings
            .iter()
            .filter(|(&d, _)| !is_rest(d))
            .filter_map(|(_, m)| m.hrv_ms)
            .filter(|v| (MIN_RMSSD_MS..=MAX_RMSSD_MS).contains(v))
            .collect();
        crate::median_of(&all_mornings)
    };

    // 2. Collect secondary awake 5-min HRV slots from quality-gated `green_ibi_quality_event` (0x80)
    //    for slots not already covered by `hrv_event`.
    let green_slots = green_ibi_5min_rmssd(inputs.green_beats);

    // Unified awake candidate slots: slot -> (unix_s, rmssd_ms, source)
    let mut awake_slots: BTreeMap<i64, (f64, f64, HrvSource)> = BTreeMap::new();
    for (slot, (t_sum, r_sum, cnt)) in primary_slots {
        let n = cnt as f64;
        awake_slots.insert(slot, (t_sum / n, r_sum / n, HrvSource::HrvEvent));
    }
    for (slot, (center_unix, rmssd)) in green_slots {
        if awake_slots.contains_key(&slot) || is_asleep(center_unix, inputs.sleep_windows) {
            continue;
        }
        awake_slots.insert(slot, (center_unix, rmssd, HrvSource::GreenIbi));
    }

    // 3. Apply sedentary MET gate (<= 1.8 MET) and bucket sedentary samples by local day.
    let mut sedentary_by_day: BTreeMap<i64, Vec<(f64, f64, HrvSource)>> = BTreeMap::new();
    let mut rejected_active_by_day: BTreeMap<i64, usize> = BTreeMap::new();

    for (slot, (unix_s, rmssd, src)) in awake_slots {
        let day = local_day_idx(unix_s, offset_s);
        if let Some(met) = slot_mean_met(slot, inputs.met_by_utc_min) {
            if met > SEDENTARY_MET_MAX {
                *rejected_active_by_day.entry(day).or_insert(0) += 1;
                continue;
            }
        }
        sedentary_by_day
            .entry(day)
            .or_default()
            .push((unix_s, rmssd, src));
    }

    // 4. Score each day with sedentary awake HRV samples against its causal trailing baseline.
    let mut all_days_stress: BTreeMap<i64, DayStress> = BTreeMap::new();
    for (&day, day_samples) in &sedentary_by_day {
        let trailing_daytime: Vec<f64> = sedentary_by_day
            .range(day - BASELINE_WINDOW_DAYS + 1..=day)
            .filter(|(&d, _)| !is_rest(d))
            .flat_map(|(_, list)| list.iter().map(|&(_, r, _)| r))
            .collect();
        let night_base = nocturnal_baseline_on(day);
        let (day_base, baseline_source) = if trailing_daytime.len() >= MIN_DAYTIME_BASELINE_SAMPLES {
            (crate::median_of(&trailing_daytime).unwrap(), "daytime_median")
        } else if let Some(nb) = night_base {
            (nb, "nocturnal_fallback")
        } else if let Some(med) = crate::median_of(&trailing_daytime) {
            (med, "daytime_provisional")
        } else {
            continue;
        };
        let ref_hrv = night_base.unwrap_or(day_base);

        let mut stressed_min = 0u32;
        let mut engaged_min = 0u32;
        let mut relaxed_min = 0u32;
        let mut restored_min = 0u32;
        let mut hrv_sum = 0.0;
        let mut has_hrv_event = false;
        let mut has_green_ibi = false;
        let mut scored_samples = Vec::with_capacity(day_samples.len());

        for &(unix_s, rmssd, src) in day_samples {
            let (intensity, zone) = classify_sample(rmssd, day_base, ref_hrv);
            match zone {
                StressZone::Restored => restored_min += SAMPLE_MINUTES,
                StressZone::Relaxed => relaxed_min += SAMPLE_MINUTES,
                StressZone::Engaged => engaged_min += SAMPLE_MINUTES,
                StressZone::Stressed => stressed_min += SAMPLE_MINUTES,
            }
            match src {
                HrvSource::HrvEvent => has_hrv_event = true,
                HrvSource::GreenIbi => has_green_ibi = true,
            }
            hrv_sum += rmssd;
            scored_samples.push([unix_s.round(), intensity, zone.code() as f64]);
        }

        let valid_samples = scored_samples.len();
        let source = match (has_hrv_event, has_green_ibi) {
            (true, true) => "mixed",
            (true, false) => "hrv_event",
            (false, true) => "green_ibi",
            (false, false) => "none",
        };
        let status = day_status(
            stressed_min,
            engaged_min,
            relaxed_min,
            restored_min,
            valid_samples,
        );
        all_days_stress.insert(
            day,
            DayStress {
                day_idx: day,
                date: format_day(day),
                stressed_min,
                engaged_min,
                relaxed_min,
                restored_min,
                valid_samples,
                rejected_active_samples: rejected_active_by_day.get(&day).copied().unwrap_or(0),
                mean_hrv_ms: (hrv_sum / valid_samples as f64).round(),
                baseline_hrv_ms: day_base.round(),
                baseline_source,
                source,
                status,
                samples: scored_samples,
            },
        );
    }

    // 5. Assemble the `stress` JSON payload (capped to the most recent STRESS_HISTORY_DAYS).
    let latest_stress_day = all_days_stress.keys().next_back().copied();
    let latest_morning_day = inputs.mornings.keys().next_back().copied();
    let anchor_day = match (latest_stress_day, latest_morning_day) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (a, b) => a.or(b),
    };

    let mut daily_map = serde_json::Map::new();
    if let Some(latest) = anchor_day {
        let cut = latest - STRESS_HISTORY_DAYS + 1;
        for (_, day) in all_days_stress.range(cut..=latest) {
            daily_map.insert(
                day.date.clone(),
                json!({
                    "date": day.date,
                    "stressed_min": day.stressed_min,
                    "engaged_min": day.engaged_min,
                    "relaxed_min": day.relaxed_min,
                    "restored_min": day.restored_min,
                    "valid_samples": day.valid_samples,
                    "rejected_active_samples": day.rejected_active_samples,
                    "mean_hrv_ms": day.mean_hrv_ms,
                    "baseline_hrv_ms": day.baseline_hrv_ms,
                    "baseline_source": day.baseline_source,
                    "source": day.source,
                    "status": day.status,
                    "samples": day.samples,
                }),
            );
        }
    }

    let latest_day_stress = all_days_stress.values().next_back();
    let has_daytime_data = !all_days_stress.is_empty();
    let latest_night_base = anchor_day.and_then(nocturnal_baseline_on);
    let stress_json = json!({
        "has_daytime_data": has_daytime_data,
        "baseline_hrv_ms": latest_day_stress.map(|d| d.baseline_hrv_ms),
        "night_baseline_hrv_ms": latest_night_base.map(f64::round),
        "baseline_source": latest_day_stress.map(|d| d.baseline_source),
        "daily": daily_map,
    });

    // 6. Compute 14-day Resilience and its 14-day trend.
    let (resilience_json, resilience_available) =
        build_resilience(inputs, &all_days_stress, anchor_day);

    Outputs {
        stress: stress_json,
        resilience: resilience_json,
        has_daytime_data,
        resilience_available,
    }
}

fn daytime_axis(all_days_stress: &BTreeMap<i64, DayStress>, day: i64) -> Option<DaytimeAxis> {
    let start = day - RESILIENCE_WINDOW_DAYS + 1;
    let valid: Vec<&DayStress> = all_days_stress
        .range(start..=day)
        .map(|(_, d)| d)
        .filter(|d| d.valid_samples >= MIN_VALID_DAY_SAMPLES)
        .collect();
    if valid.len() < MIN_DAYTIME_RESILIENCE_DAYS {
        return None;
    }

    let mut w_sum = 0.0;
    let mut balance_sum = 0.0;
    let mut stressed_sum = 0.0;
    let mut restored_sum = 0.0;

    for d in &valid {
        let total = (d.stressed_min + d.engaged_min + d.relaxed_min + d.restored_min).max(1) as f64;
        // Restorative balance over the day: +1 = fully restored, -1 = fully stressed.
        // Relaxed carries gentle positive recovery credit; engaged is mild non-strain arousal.
        let net_balance = ((d.restored_min as f64 + 0.35 * d.relaxed_min as f64)
            - (d.stressed_min as f64 + 0.15 * d.engaged_min as f64))
            / total;
        let w = recency_weight(d.day_idx, start);
        w_sum += w;
        balance_sum += w * net_balance;
        stressed_sum += d.stressed_min as f64;
        restored_sum += d.restored_min as f64;
    }

    let weighted_balance = balance_sum / w_sum;
    let score = curve(
        weighted_balance,
        &[
            (-0.65, 15.0),
            (-0.35, 42.0),
            (-0.15, 64.0),
            (0.0, 78.0),
            (0.18, 88.0),
            (0.38, 96.0),
            (0.60, 100.0),
        ],
    );
    let n = valid.len() as f64;
    let avg_stressed_min = (stressed_sum / n).round();
    let avg_restored_min = (restored_sum / n).round();
    let note = format!(
        "Avg {avg_stressed_min:.0} min stressed and {avg_restored_min:.0} min restored over {} days",
        valid.len()
    );
    Some(DaytimeAxis {
        score,
        valid_days: valid.len(),
        avg_stressed_min,
        avg_restored_min,
        note,
    })
}

fn nighttime_axis(inputs: &Inputs, day: i64) -> Option<NighttimeAxis> {
    let start = day - RESILIENCE_WINDOW_DAYS + 1;
    let window: Vec<(i64, &Morning)> = inputs
        .mornings
        .range(start..=day)
        .filter(|(_, m)| m.hrv_ms.is_some() || m.lowest_hr.is_some() || m.sleep_score.is_some())
        .map(|(&d, m)| (d, m))
        .collect();
    if window.len() < MIN_RESILIENCE_DAYS {
        return None;
    }

    // 60-day personal baselines (prefer strictly prior nights; include window when history is short).
    // Rest Mode nights are excluded so illness or travel does not shift personal baselines.
    let is_rest = |d: i64| inputs.rest_schedule.is_some_and(|s| s.is_rest_day(d));
    let baseline_values = |pick: fn(&Morning) -> Option<f64>| -> Vec<f64> {
        let prior: Vec<f64> = inputs
            .mornings
            .range(day - NIGHT_BASELINE_WINDOW_DAYS..day)
            .filter(|(&d, _)| !is_rest(d))
            .filter_map(|(_, m)| pick(m))
            .collect();
        if prior.len() >= MIN_RESILIENCE_DAYS {
            prior
        } else {
            inputs
                .mornings
                .range(day - NIGHT_BASELINE_WINDOW_DAYS + 1..=day)
                .filter(|(&d, _)| !is_rest(d))
                .filter_map(|(_, m)| pick(m))
                .collect()
        }
    };

    let weighted_avg = |pick: fn(&Morning) -> Option<f64>| -> Option<f64> {
        let mut w_sum = 0.0;
        let mut val_sum = 0.0;
        for &(d, m) in &window {
            if let Some(v) = pick(m) {
                let w = recency_weight(d, start);
                w_sum += w;
                val_sum += w * v;
            }
        }
        (w_sum > 0.0).then(|| val_sum / w_sum)
    };

    let mut parts: Vec<(f64, f64)> = Vec::new();
    let mut notes: Vec<String> = Vec::new();

    let avg_hrv = weighted_avg(|m| m.hrv_ms);
    let hrv_hist = baseline_values(|m| m.hrv_ms);
    let hrv_floor = average(&hrv_hist).unwrap_or(0.0) * 0.05;
    if let (Some(val), Some((mean, sd))) = (avg_hrv, mean_sd(&hrv_hist, hrv_floor.max(1.0))) {
        let z = (val - mean) / sd;
        parts.push((
            curve(
                z,
                &[
                    (-2.0, 20.0),
                    (-1.0, 52.0),
                    (-0.3, 74.0),
                    (0.0, 84.0),
                    (0.5, 92.0),
                    (1.2, 100.0),
                ],
            ),
            0.40,
        ));
        notes.push(format!("HRV {val:.0} ms (baseline {mean:.0})"));
    }

    let avg_rhr = weighted_avg(|m| m.lowest_hr);
    let rhr_hist = baseline_values(|m| m.lowest_hr);
    if let (Some(val), Some((mean, sd))) = (avg_rhr, mean_sd(&rhr_hist, 1.5)) {
        let z = (val - mean) / sd;
        parts.push((
            curve(
                z,
                &[
                    (-1.2, 100.0),
                    (-0.5, 92.0),
                    (0.0, 84.0),
                    (0.5, 72.0),
                    (1.2, 50.0),
                    (2.2, 20.0),
                ],
            ),
            0.35,
        ));
        notes.push(format!("resting HR {val:.0} bpm (baseline {mean:.0})"));
    }

    let avg_sleep = weighted_avg(|m| m.sleep_score);
    let debt_score = (inputs.debt_min)(day).map(|debt| {
        curve(
            debt,
            &[
                (0.0, 100.0),
                (180.0, 85.0),
                (360.0, 70.0),
                (540.0, 55.0),
                (840.0, 30.0),
                (1200.0, 0.0),
            ],
        )
    });
    let sleep_quality = match (avg_sleep, debt_score) {
        (Some(s), Some(d)) => Some(0.6 * s + 0.4 * d),
        (Some(s), None) => Some(s),
        (None, Some(d)) => Some(d),
        (None, None) => None,
    };
    if let Some(sq) = sleep_quality {
        parts.push((sq.clamp(0.0, 100.0), 0.25));
        if let Some(s) = avg_sleep {
            notes.push(format!("sleep avg {s:.0}"));
        }
    }

    if parts.is_empty() {
        return None;
    }
    let w_total: f64 = parts.iter().map(|p| p.1).sum();
    let score = parts.iter().map(|p| p.0 * p.1).sum::<f64>() / w_total;
    let note = if notes.is_empty() {
        format!("Over {} nights", window.len())
    } else {
        format!("{} over {} nights", notes.join(", "), window.len())
    };
    Some(NighttimeAxis {
        score,
        valid_nights: window.len(),
        avg_hrv_ms: avg_hrv.map(f64::round),
        avg_rhr_bpm: avg_rhr.map(f64::round),
        avg_sleep_score: avg_sleep.map(f64::round),
        note,
    })
}

fn evaluate_resilience_on(
    inputs: &Inputs,
    all_days_stress: &BTreeMap<i64, DayStress>,
    day: i64,
) -> (Option<f64>, Option<DaytimeAxis>, Option<NighttimeAxis>, bool) {
    let nt = nighttime_axis(inputs, day);
    let dt = daytime_axis(all_days_stress, day);
    match (&dt, &nt) {
        (Some(d), Some(n)) => (Some((0.45 * d.score + 0.55 * n.score).round()), dt, nt, false),
        (None, Some(n)) => (Some(n.score.round()), None, nt, true),
        _ => (None, dt, nt, false),
    }
}

fn resilience_explanation(
    level: &str,
    provisional: bool,
    dt: Option<&DaytimeAxis>,
    nt: Option<&NighttimeAxis>,
) -> String {
    let lead = match level {
        "Exceptional" => "Exceptional capacity to absorb daily strain.",
        "Strong" => "Strong capacity to absorb daily strain.",
        "Solid" => "Solid, steady balance between strain and recovery.",
        "Adequate" => "Adequate reserve, with some recovery debt building.",
        _ => "Limited recovery reserve right now; prioritize rest and lighter days.",
    };
    if provisional {
        return format!(
            "{lead} Provisional: based on overnight recovery so far; daytime stress will blend in once awake HRV is collected."
        );
    }
    match (dt, nt) {
        (Some(d), Some(n)) => {
            if n.score >= 82.0 && d.score >= 78.0 {
                format!("{lead} Both overnight recovery and daytime restoration are supporting you.")
            } else if n.score < d.score - 10.0 {
                format!("{lead} Daytime stress is well managed, while overnight recovery is lagging behind your baseline.")
            } else if d.score < n.score - 10.0 {
                format!("{lead} Overnight recovery is holding up, while daytime stress load has been elevated.")
            } else {
                format!("{lead} Overnight recovery and daytime balance are tracking together over the last 14 days.")
            }
        }
        _ => lead.to_string(),
    }
}

fn build_resilience(
    inputs: &Inputs,
    all_days_stress: &BTreeMap<i64, DayStress>,
    anchor_day: Option<i64>,
) -> (Value, bool) {
    let Some(latest) = anchor_day else {
        return (
            json!({
                "available": false,
                "provisional": false,
                "status": "building",
                "date": Value::Null,
                "score": Value::Null,
                "grade": Value::Null,
                "level": Value::Null,
                "window_days": RESILIENCE_WINDOW_DAYS,
                "min_days": MIN_RESILIENCE_DAYS,
                "days_with_data": 0,
                "daytime": Value::Null,
                "nighttime": Value::Null,
                "explanation": format!("Wear the ring for at least {MIN_RESILIENCE_DAYS} nights over 14 days to build Resilience."),
                "trend": [],
            }),
            false,
        );
    };

    let window_start = latest - RESILIENCE_WINDOW_DAYS + 1;
    let nights_in_window = inputs
        .mornings
        .range(window_start..=latest)
        .filter(|(_, m)| m.hrv_ms.is_some() || m.lowest_hr.is_some() || m.sleep_score.is_some())
        .count();

    let (score, dt, nt, provisional) = evaluate_resilience_on(inputs, all_days_stress, latest);

    let Some(score) = score else {
        return (
            json!({
                "available": false,
                "provisional": false,
                "status": "building",
                "date": format_day(latest),
                "score": Value::Null,
                "grade": Value::Null,
                "level": Value::Null,
                "window_days": RESILIENCE_WINDOW_DAYS,
                "min_days": MIN_RESILIENCE_DAYS,
                "days_with_data": nights_in_window,
                "daytime": Value::Null,
                "nighttime": Value::Null,
                "explanation": format!(
                    "Building your baseline ({nights_in_window} of {MIN_RESILIENCE_DAYS} nights recorded in the past {RESILIENCE_WINDOW_DAYS} days)."
                ),
                "trend": [],
            }),
            false,
        );
    };

    let mut trend = Vec::with_capacity(RESILIENCE_WINDOW_DAYS as usize);
    for d in window_start..=latest {
        let (s, d_ax, n_ax, _) = evaluate_resilience_on(inputs, all_days_stress, d);
        if s.is_some() || d_ax.is_some() || n_ax.is_some() {
            trend.push(json!({
                "date": format_day(d),
                "score": s,
                "grade": s.map(grade),
                "level": s.map(resilience_level),
                "daytime_score": d_ax.map(|a| a.score.round()),
                "nighttime_score": n_ax.map(|a| a.score.round()),
            }));
        }
    }

    let level = resilience_level(score);
    let letter = grade(score);
    let explanation = resilience_explanation(level, provisional, dt.as_ref(), nt.as_ref());

    let daytime_json = dt.map(|a| {
        json!({
            "score": a.score.round(),
            "grade": grade(a.score),
            "valid_days": a.valid_days,
            "avg_stressed_min": a.avg_stressed_min,
            "avg_restored_min": a.avg_restored_min,
            "note": a.note,
        })
    });
    let nighttime_json = nt.map(|a| {
        json!({
            "score": a.score.round(),
            "grade": grade(a.score),
            "valid_nights": a.valid_nights,
            "avg_hrv_ms": a.avg_hrv_ms,
            "avg_rhr_bpm": a.avg_rhr_bpm,
            "avg_sleep_score": a.avg_sleep_score,
            "note": a.note,
        })
    });

    (
        json!({
            "available": true,
            "provisional": provisional,
            "status": if provisional { "provisional" } else { "ready" },
            "date": format_day(latest),
            "score": score,
            "grade": letter,
            "level": level,
            "window_days": RESILIENCE_WINDOW_DAYS,
            "min_days": MIN_RESILIENCE_DAYS,
            "days_with_data": nights_in_window,
            "daytime": daytime_json,
            "nighttime": nighttime_json,
            "explanation": explanation,
            "trend": trend,
        }),
        true,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAY0_UNIX: f64 = 1_789_257_600.0; // 2026-09-13 00:00:00 UTC
    const DAY0_IDX: i64 = 20_709; // 1789257600 / 86400

    #[test]
    fn zone_classification_scales_with_baseline_and_has_four_zones() {
        // Baseline 50 ms, ref 50 ms -> dead_zone=3, zone_thresh=9, sat=22.5
        let (i_restored, z_restored) = classify_sample(68.0, 50.0, 50.0);
        assert_eq!(z_restored, StressZone::Restored);
        assert!(i_restored <= 25.0, "got {i_restored}");

        let (i_relaxed, z_relaxed) = classify_sample(53.0, 50.0, 50.0);
        assert_eq!(z_relaxed, StressZone::Relaxed);
        assert!(i_relaxed > 25.0 && i_relaxed <= 50.0, "got {i_relaxed}");

        let (i_base, z_base) = classify_sample(50.0, 50.0, 50.0);
        assert_eq!(i_base, 50.0);
        assert_eq!(z_base, StressZone::Relaxed);

        let (i_engaged, z_engaged) = classify_sample(46.0, 50.0, 50.0);
        assert_eq!(z_engaged, StressZone::Engaged);
        assert!(i_engaged > 50.0 && i_engaged < 75.0, "got {i_engaged}");

        let (i_stressed, z_stressed) = classify_sample(34.0, 50.0, 50.0);
        assert_eq!(z_stressed, StressZone::Stressed);
        assert!(i_stressed >= 75.0, "got {i_stressed}");

        // Saturation bounds 0..100 cleanly
        assert_eq!(classify_sample(150.0, 50.0, 50.0).0, 0.0);
        assert_eq!(classify_sample(5.0, 50.0, 50.0).0, 100.0);
    }

    #[test]
    fn sedentary_gating_and_sleep_window_exclusion_filter_samples() {
        let sleep_windows = vec![(DAY0_UNIX, DAY0_UNIX + 7.0 * 3600.0)];
        // One sample during sleep (03:00), one during active run (10:00, MET 5.5),
        // two during sedentary desk time (12:00 & 12:05, MET 1.1).
        let hrv_samples = vec![
            (DAY0_UNIX + 3.0 * 3600.0, 70.0),
            (DAY0_UNIX + 10.0 * 3600.0, 22.0),
            (DAY0_UNIX + 12.0 * 3600.0, 35.0),
            (DAY0_UNIX + 12.0 * 3600.0 + 300.0, 66.0),
        ];
        let mut met = BTreeMap::new();
        // 10:00 slot -> active (5.5 MET)
        let active_min = ((DAY0_UNIX + 10.0 * 3600.0) / 60.0).floor() as i64;
        for m in active_min..active_min + 5 {
            met.insert(m, (5.5, 1));
        }
        // 12:00..12:10 -> sedentary (1.1 MET)
        let desk_min = ((DAY0_UNIX + 12.0 * 3600.0) / 60.0).floor() as i64;
        for m in desk_min..desk_min + 10 {
            met.insert(m, (1.1, 1));
        }
        let mut mornings = BTreeMap::new();
        mornings.insert(
            DAY0_IDX,
            Morning {
                in_bed_s: 7.0 * 3600.0,
                sleep_score: Some(85.0),
                hrv_ms: Some(50.0),
                lowest_hr: Some(52.0),
                skin_temp: Some(35.0),
            },
        );

        let out = build(&Inputs {
            tz: 0.0,
            sleep_windows: &sleep_windows,
            hrv_samples: &hrv_samples,
            green_beats: &[],
            met_by_utc_min: &met,
            mornings: &mornings,
            debt_min: &|_| None,
            rest_schedule: None,
        });

        assert!(out.has_daytime_data);
        let day = &out.stress["daily"]["2026-09-13"];
        assert_eq!(day["valid_samples"], 2, "{day}");
        assert_eq!(day["rejected_active_samples"], 1, "{day}");
        // Only 2 daytime samples (< 6), so baseline falls back to nocturnal 50 ms.
        assert_eq!(day["baseline_source"], "nocturnal_fallback");
        assert_eq!(day["baseline_hrv_ms"], 50.0);
        // 35 ms -> Stressed (5 min), 66 ms -> Restored (5 min)
        assert_eq!(day["stressed_min"], 5);
        assert_eq!(day["restored_min"], 5);
        assert_eq!(day["status"], "insufficient");
    }

    #[test]
    fn green_ibi_fallback_computes_rmssd_and_filters_artifacts() {
        // Build 20 consecutive beats at ~14:00 UTC alternating 980 / 1020 ms -> true RMSSD = 40 ms.
        // Inject one rejected beat (quality=0) and one massive ectopic spike (+400 ms) that must be ignored.
        let base_t = DAY0_UNIX + 14.0 * 3600.0 + 30.0;
        let mut beats = Vec::new();
        let mut t = base_t;
        for i in 0..20 {
            let ibi = if i % 2 == 0 { 980.0 } else { 1020.0 };
            beats.push((t, ibi));
            t += ibi / 1000.0;
        }
        // Add an isolated artifact jump 0.5 s later (diff = 400 ms > 250 ms)
        beats.push((t + 0.5, 1420.0));

        let mut mornings = BTreeMap::new();
        mornings.insert(
            DAY0_IDX,
            Morning {
                hrv_ms: Some(50.0),
                ..Default::default()
            },
        );

        let out = build(&Inputs {
            tz: 0.0,
            sleep_windows: &[],
            hrv_samples: &[],
            green_beats: &beats,
            met_by_utc_min: &BTreeMap::new(),
            mornings: &mornings,
            debt_min: &|_| None,
            rest_schedule: None,
        });

        let day = &out.stress["daily"]["2026-09-13"];
        assert_eq!(day["valid_samples"], 1, "{day}");
        assert_eq!(day["source"], "green_ibi");
        assert_eq!(day["mean_hrv_ms"], 40.0);
    }

    #[test]
    fn resilience_requires_minimum_history_then_scores_provisional_and_full() {
        // 3 nights only -> unavailable / building
        let mut mornings = BTreeMap::new();
        for d in 0..3 {
            mornings.insert(
                DAY0_IDX + d,
                Morning {
                    in_bed_s: 8.0 * 3600.0,
                    sleep_score: Some(86.0),
                    hrv_ms: Some(55.0),
                    lowest_hr: Some(51.0),
                    skin_temp: Some(35.0),
                },
            );
        }
        let early = build(&Inputs {
            tz: 0.0,
            sleep_windows: &[],
            hrv_samples: &[],
            green_beats: &[],
            met_by_utc_min: &BTreeMap::new(),
            mornings: &mornings,
            debt_min: &|_| Some(30.0),
            rest_schedule: None,
        });
        assert!(!early.resilience_available);
        assert_eq!(early.resilience["status"], "building");
        assert_eq!(early.resilience["days_with_data"], 3);

        // 14 nights, no daytime HRV -> provisional (nocturnal recovery only)
        for d in 3..14 {
            mornings.insert(
                DAY0_IDX + d,
                Morning {
                    in_bed_s: 8.0 * 3600.0,
                    sleep_score: Some(88.0),
                    hrv_ms: Some(56.0 + (d % 2) as f64 * 2.0),
                    lowest_hr: Some(50.0),
                    skin_temp: Some(35.0),
                },
            );
        }
        let provisional = build(&Inputs {
            tz: 0.0,
            sleep_windows: &[],
            hrv_samples: &[],
            green_beats: &[],
            met_by_utc_min: &BTreeMap::new(),
            mornings: &mornings,
            debt_min: &|_| Some(30.0),
            rest_schedule: None,
        });
        assert!(provisional.resilience_available);
        assert_eq!(provisional.resilience["status"], "provisional");
        assert_eq!(provisional.resilience["provisional"], true);
        assert!(provisional.resilience["daytime"].is_null());
        assert!(provisional.resilience["nighttime"]["score"].as_f64().unwrap() >= 80.0);

        // Add 10 days of mostly restorative daytime HRV -> full non-provisional Resilience
        let mut hrv_samples = Vec::new();
        for d in 0..14 {
            let base = DAY0_UNIX + d as f64 * 86_400.0 + 10.0 * 3600.0;
            for s in 0..12 {
                // Early days set baseline around 45 ms; recent days sit higher (restored)
                let val = if d < 4 { 44.0 } else { 60.0 };
                hrv_samples.push((base + s as f64 * 300.0, val));
            }
        }
        let full = build(&Inputs {
            tz: 0.0,
            sleep_windows: &[],
            hrv_samples: &hrv_samples,
            green_beats: &[],
            met_by_utc_min: &BTreeMap::new(),
            mornings: &mornings,
            debt_min: &|_| Some(20.0),
            rest_schedule: None,
        });
        assert!(full.resilience_available);
        assert_eq!(full.resilience["status"], "ready");
        assert_eq!(full.resilience["provisional"], false);
        assert!(full.resilience["daytime"]["score"].as_f64().is_some());
        assert!(full.resilience["score"].as_f64().unwrap() >= 80.0);
        assert!(matches!(
            full.resilience["level"].as_str(),
            Some("Strong" | "Exceptional")
        ));
        assert!(!full.resilience["trend"].as_array().unwrap().is_empty());
    }

    #[test]
    fn resilience_levels_cover_all_five_tiers() {
        assert_eq!(resilience_level(94.0), "Exceptional");
        assert_eq!(resilience_level(84.0), "Strong");
        assert_eq!(resilience_level(72.0), "Solid");
        assert_eq!(resilience_level(56.0), "Adequate");
        assert_eq!(resilience_level(40.0), "Limited");
    }

    #[test]
    fn extract_green_beats_skips_unaccepted_quality() {
        let decoded = json!({
            "ibi_ms": [1000, 900, 950],
            "quality": [1, 0, 1]
        });
        let mut beats = Vec::new();
        extract_green_beats(1000.0, &decoded, &mut beats);
        assert_eq!(beats.len(), 2);
        // Walked backwards: 950 (quality 1), 900 (skipped), 1000 (quality 1)
        assert_eq!(beats[0].1, 950.0);
        assert_eq!(beats[1].1, 1000.0);
    }

    #[test]
    fn rest_mode_excludes_days_from_stress_and_resilience_baselines() {
        let mut mornings = BTreeMap::new();
        let mut hrv_samples = Vec::new();
        for d in 0..14 {
            let sick = (7..=11).contains(&d);
            mornings.insert(
                DAY0_IDX + d,
                Morning {
                    in_bed_s: 8.0 * 3600.0,
                    sleep_score: Some(85.0),
                    hrv_ms: Some(if sick { 18.0 } else { 58.0 }),
                    lowest_hr: Some(if sick { 72.0 } else { 51.0 }),
                    skin_temp: Some(35.0),
                },
            );
            let base = DAY0_UNIX + d as f64 * 86_400.0 + 11.0 * 3600.0;
            for s in 0..8 {
                let val = if sick { 18.0 } else { 50.0 };
                hrv_samples.push((base + s as f64 * 300.0, val));
            }
        }
        let sched = crate::rest_mode::RestSchedule::from_periods(vec![crate::rest_mode::RestPeriod {
            id: "sick".into(),
            start_day: format_day(DAY0_IDX + 7),
            end_day: Some(format_day(DAY0_IDX + 11)),
            reason: "sick".into(),
            note: None,
        }]);
        let protected = build(&Inputs {
            tz: 0.0,
            sleep_windows: &[],
            hrv_samples: &hrv_samples,
            green_beats: &[],
            met_by_utc_min: &BTreeMap::new(),
            mornings: &mornings,
            debt_min: &|_| Some(0.0),
            rest_schedule: Some(&sched),
        });
        assert_eq!(protected.stress["baseline_hrv_ms"], 50.0);
        assert_eq!(protected.stress["night_baseline_hrv_ms"], 58.0);
    }
}
