//! Circadian Rhythm, Sleep Regularity Index (SRI), Social Jetlag & Adaptive Bedtime Window.
//!
//! Pure Rust over the existing decoded ring data (`nights` sleep windows and
//! `sleep_temp_event` nocturnal skin temperature). Zero proprietary models.
//!
//! ## Metrics
//!
//! 1. **Sleep Regularity Index (SRI, 0–100)**
//!    Probability (scaled `0–100`) that the wearer is in the same sleep/wake state at two
//!    time points 24 hours apart, evaluated at 5-minute epoch resolution (`288` epochs per
//!    local day) over a rolling 14-day window. Requires at least [`MIN_SRI_PAIRS`] valid
//!    consecutive day pairs (both days have a recorded main sleep) so unworn gaps are
//!    never treated as 24 hours awake.
//!    (Relation to Phillips et al. *Sci Rep* 2017 `−100..+100` scale: `2 × SRI_pct − 100`.)
//! 2. **Circular Sleep Midpoint, Variability & Social Jetlag**
//!    Circular mean and circular standard deviation of bedtime, wake time, and sleep
//!    midpoint over the trailing 14-day window (correctly handles times straddling
//!    midnight, e.g. `23:45` and `00:15` → mean `00:00`, SD `15 min`). Social jetlag is
//!    the signed circular difference between weekend (Fri/Sat nights → Sat/Sun wakes) and
//!    weekday (Sun–Thu nights → Mon–Fri wakes) midpoints.
//! 3. **Nocturnal Temperature Nadir ($T_{\min}$) Proxy**
//!    When nights have sufficient `sleep_temp_event` coverage (never generic `temp_event`),
//!    samples are binned into 5-minute slots, smoothed with a centered 35-minute moving
//!    average, edge-trimmed by 15 minutes on each end, and searched for the nightly minimum
//!    time as a circadian phase proxy. Reports median clock time and 14-day drift.
//! 4. **Adaptive Bedtime Window**
//!    Recommended 45-minute bedtime range anchored to the wearer's habitual (non-rest)
//!    midpoint and personalized sleep need, gently shifted up to 60 min earlier when
//!    14-day sleep debt is elevated.

use std::collections::{BTreeMap, BTreeSet};
use std::f64::consts::PI;

use serde_json::{json, Value};

use crate::readiness::grade;
use crate::rest_mode::format_day;

/// Rolling evaluation window for SRI, consistency, $T_{\min}$, and schedule bars.
pub const WINDOW_DAYS: i64 = 14;
/// 5-minute epoch resolution across each 24-hour local day (`24 * 60 / 5 = 288`).
pub const EPOCH_MINUTES: usize = 5;
pub const EPOCHS_PER_DAY: usize = 1440 / EPOCH_MINUTES;
/// Minimum consecutive recorded day pairs required before reporting SRI.
pub const MIN_SRI_PAIRS: usize = 5;
/// Minimum main sleeps required for habitual midpoint, variability, and bedtime window.
pub const MIN_CONSISTENCY_NIGHTS: usize = 3;
/// Minimum weekday / weekend nights required for Social Jetlag.
pub const MIN_WEEKDAY_NIGHTS: usize = 2;
pub const MIN_WEEKEND_NIGHTS: usize = 2;
/// Minimum nocturnal temperature samples covering at least 3 hours inside a night window.
const MIN_TEMP_SAMPLES: usize = 12;
const MIN_TEMP_SPAN_S: f64 = 3.0 * 3600.0;
const MIN_TEMP_VAL_C: f64 = 25.0;
const MAX_TEMP_VAL_C: f64 = 42.0;
/// Centered smoothing half-width (in 5-min bins): 3 → 7 bins = 35 minutes.
const TEMP_SMOOTH_HALF_BINS: usize = 3;
/// Minimum valid nights required to report median $T_{\min}$ (and drift).
pub const MIN_NADIR_NIGHTS: usize = 3;
const MIN_NADIR_DRIFT_NIGHTS: usize = 4;
/// Recommended bedtime window width (minutes).
const BEDTIME_WINDOW_HALF_MIN: f64 = 22.5;
/// Maximum earlier shift applied for elevated 14-day sleep debt (minutes).
const MAX_DEBT_SHIFT_MIN: f64 = 60.0;
/// Minimum sleep duration (seconds) for a sleep window to count as a main sleep.
const MIN_MAIN_SLEEP_S: f64 = 3.0 * 3600.0;

/// One main sleep night with timing and optional nocturnal `sleep_temp_event` series.
#[derive(Clone, Debug)]
pub struct NightTiming {
    /// Local calendar day index (days since 1970-01-01) when the wearer woke up.
    pub wake_day: i64,
    pub wake_ymd: String,
    pub start_unix: f64,
    pub end_unix: f64,
    /// Nocturnal skin-temperature `(unix_s, temp_c)` samples strictly from `sleep_temp_event`.
    pub temp_t_unix: Vec<(f64, f64)>,
    pub is_rest_day: bool,
}

/// Inputs required to build the `"circadian"` summary JSON payload.
pub struct Inputs<'a> {
    pub tz: f64,
    /// All dated sleep periods (main sleeps; shorter windows are filtered internally).
    pub nights: &'a [NightTiming],
    /// All dated sleep windows `(start_unix, end_unix)`, including naps, for the 24 h SRI grid.
    pub all_sleep_windows: &'a [(f64, f64)],
    /// Current 14-day cumulative sleep debt in minutes, if known.
    pub sleep_debt_min: Option<f64>,
    /// Personalized nightly sleep need in hours (defaults to 8.0 when unpersonalized).
    pub sleep_need_h: f64,
}

/// Format minutes past midnight (`0..1440`) as `HH:MM`, rounded to nearest minute.
pub fn format_hm(minutes: f64) -> String {
    let rounded = (minutes.round() as i64).rem_euclid(1440);
    format!("{:02}:{:02}", rounded / 60, rounded % 60)
}

/// Convert a UTC unix timestamp into local minutes past midnight in `[0, 1440)`.
fn local_minute_of_day(unix_s: f64, offset_s: i64) -> f64 {
    let local_s = unix_s + offset_s as f64;
    let sod = local_s.rem_euclid(86_400.0);
    sod / 60.0
}

/// Return true if `wake_day` is a weekend morning (Saturday or Sunday wake = Friday or Saturday night).
pub fn is_weekend_wake(wake_day: i64) -> bool {
    // 1970-01-01 (day 0) is Thursday -> (0 + 3) % 7 = 3 (Mon=0..Fri=4, Sat=5, Sun=6).
    let wd = (wake_day + 3).rem_euclid(7);
    wd == 5 || wd == 6
}

/// Circular mean (in `[0, 1440)`) and circular standard deviation (minutes) of clock times.
pub fn circular_stats_min(minutes: &[f64]) -> Option<(f64, f64)> {
    if minutes.is_empty() {
        return None;
    }
    let scale = 2.0 * PI / 1440.0;
    let (mut cos_sum, mut sin_sum) = (0.0, 0.0);
    for &m in minutes {
        let theta = m * scale;
        cos_sum += theta.cos();
        sin_sum += theta.sin();
    }
    let n = minutes.len() as f64;
    let c = cos_sum / n;
    let s = sin_sum / n;
    let r = (c * c + s * s).sqrt().clamp(1e-9, 1.0);
    let mean_theta = s.atan2(c).rem_euclid(2.0 * PI);
    let mean_min = mean_theta / scale;
    let sd_rad = (-2.0 * r.ln()).max(0.0).sqrt();
    let sd_min = sd_rad / scale;
    Some((mean_min, sd_min))
}

/// Signed circular difference `a - b` in minutes, wrapped to `[-720, +720)`.
pub fn signed_circ_diff_min(a: f64, b: f64) -> f64 {
    (a - b + 720.0).rem_euclid(1440.0) - 720.0
}

/// Unwrap clock hour relative to a nocturnal axis (`18:00..12:00` → `18.0..36.0`).
fn nocturnal_start_hour(start_min: f64) -> f64 {
    let h = start_min / 60.0;
    if h < 12.0 {
        h + 24.0
    } else {
        h
    }
}

/// Round minutes-past-midnight to the nearest 5-minute increment.
fn round_to_5min(minutes: f64) -> f64 {
    ((minutes / 5.0).round() * 5.0).rem_euclid(1440.0)
}

/// Pick the longest main sleep per `wake_day`, sorted ascending by `wake_day`.
fn primary_main_nights(nights: &[NightTiming]) -> Vec<&NightTiming> {
    let mut by_day: BTreeMap<i64, &NightTiming> = BTreeMap::new();
    for n in nights {
        let dur = n.end_unix - n.start_unix;
        if !dur.is_finite() || dur < MIN_MAIN_SLEEP_S {
            continue;
        }
        let replace = by_day
            .get(&n.wake_day)
            .is_none_or(|prev| dur > (prev.end_unix - prev.start_unix));
        if replace {
            by_day.insert(n.wake_day, n);
        }
    }
    by_day.into_values().collect()
}

/// Build binary sleep/wake epoch vector (`EPOCHS_PER_DAY` × 5 min) for local calendar day `day`.
fn day_sleep_mask(day: i64, offset_s: i64, sleep_windows: &[(f64, f64)]) -> Vec<bool> {
    let day_start = (day * 86_400 - offset_s) as f64;
    let epoch_s = (EPOCH_MINUTES * 60) as f64;
    let mut mask = vec![false; EPOCHS_PER_DAY];
    for (idx, slot) in mask.iter_mut().enumerate() {
        let mid = day_start + (idx as f64 + 0.5) * epoch_s;
        if sleep_windows.iter().any(|&(s, e)| mid >= s && mid <= e) {
            *slot = true;
        }
    }
    mask
}

/// Compute Sleep Regularity Index (`0..=100`) over valid consecutive pairs in `[window_start, window_end]`.
/// Returns `(score, pairs_count)` when at least `MIN_SRI_PAIRS` consecutive pairs exist.
pub fn compute_sri_in_window(
    day_masks: &BTreeMap<i64, Vec<bool>>,
    window_start: i64,
    window_end: i64,
) -> Option<(f64, usize)> {
    let mut matches = 0usize;
    let mut total = 0usize;
    let mut pairs = 0usize;
    for d in window_start..window_end {
        let (Some(a), Some(b)) = (day_masks.get(&d), day_masks.get(&(d + 1))) else {
            continue;
        };
        if a.len() != b.len() || a.is_empty() {
            continue;
        }
        pairs += 1;
        total += a.len();
        matches += a.iter().zip(b.iter()).filter(|(x, y)| x == y).count();
    }
    if pairs < MIN_SRI_PAIRS || total == 0 {
        return None;
    }
    Some((matches as f64 / total as f64 * 100.0, pairs))
}

/// Estimate the nightly nocturnal skin-temperature nadir `(minute_of_day, temp_c)`.
///
/// Bins valid `sleep_temp_event` readings into 5-minute slots across `[start_unix, end_unix]`,
/// applies a centered 35-minute moving average over occupied bins, trims 15 minutes from
/// sleep onset and wake-up (to avoid blanket-warming and wake-removal edge artifacts), and
/// picks the minimum smoothed temperature bin.
pub fn estimate_temp_nadir(night: &NightTiming, offset_s: i64) -> Option<(f64, f64)> {
    let span_s = night.end_unix - night.start_unix;
    if !span_s.is_finite() || span_s < MIN_TEMP_SPAN_S {
        return None;
    }
    let valid: Vec<(f64, f64)> = night
        .temp_t_unix
        .iter()
        .copied()
        .filter(|&(t, c)| {
            t.is_finite()
                && c.is_finite()
                && t >= night.start_unix
                && t <= night.end_unix
                && (MIN_TEMP_VAL_C..=MAX_TEMP_VAL_C).contains(&c)
        })
        .collect();
    if valid.len() < MIN_TEMP_SAMPLES {
        return None;
    }
    let t_min_seen = valid.iter().map(|&(t, _)| t).fold(f64::INFINITY, f64::min);
    let t_max_seen = valid.iter().map(|&(t, _)| t).fold(f64::NEG_INFINITY, f64::max);
    if t_max_seen - t_min_seen < MIN_TEMP_SPAN_S * 0.5 {
        return None;
    }

    let bin_s = (EPOCH_MINUTES * 60) as f64;
    let n_bins = (span_s / bin_s).ceil().max(1.0) as usize;
    let mut bins: Vec<Vec<f64>> = vec![Vec::new(); n_bins];
    for (t, c) in valid {
        let idx = (((t - night.start_unix) / bin_s).floor() as isize)
            .clamp(0, n_bins as isize - 1) as usize;
        bins[idx].push(c);
    }
    let bin_meds: Vec<Option<f64>> = bins.iter().map(|vals| crate::median_of(vals)).collect();

    let occupied = bin_meds.iter().filter(|b| b.is_some()).count();
    if occupied < 6 {
        return None;
    }

    // Centered moving average over occupied bins in `[i - half, i + half]`.
    let smoothed: Vec<Option<f64>> = (0..n_bins)
        .map(|i| {
            bin_meds[i]?;
            let lo = i.saturating_sub(TEMP_SMOOTH_HALF_BINS);
            let hi = (i + TEMP_SMOOTH_HALF_BINS + 1).min(n_bins);
            let mut sum = 0.0;
            let mut cnt = 0usize;
            for v in bin_meds[lo..hi].iter().flatten() {
                sum += *v;
                cnt += 1;
            }
            (cnt > 0).then(|| sum / cnt as f64)
        })
        .collect();

    // Trim first/last 15 minutes (3 × 5-min bins) when enough interior bins exist.
    let trim = if n_bins >= 18 { 3 } else { 0 };
    let search_lo = trim;
    let search_hi = n_bins.saturating_sub(trim);

    let mut best: Option<(usize, f64)> = None;
    for (idx, val) in smoothed
        .iter()
        .enumerate()
        .take(search_hi)
        .skip(search_lo)
    {
        if let Some(temp) = val {
            if best.is_none_or(|(_, bt)| *temp < bt) {
                best = Some((idx, *temp));
            }
        }
    }
    // Fall back to full window if edge trim left nothing occupied.
    if best.is_none() {
        for (idx, val) in smoothed.iter().enumerate() {
            if let Some(temp) = val {
                if best.is_none_or(|(_, bt)| *temp < bt) {
                    best = Some((idx, *temp));
                }
            }
        }
    }
    let (idx, temp_c) = best?;
    let nadir_unix = night.start_unix + (idx as f64 + 0.5) * bin_s;
    let min_of_day = local_minute_of_day(nadir_unix, offset_s);
    Some((min_of_day, (temp_c * 100.0).round() / 100.0))
}

/// Circular median of clock minutes (computed by unwrapping around the circular mean).
fn circular_median_min(minutes: &[f64]) -> Option<f64> {
    let (mean_m, _) = circular_stats_min(minutes)?;
    let unwrapped: Vec<f64> = minutes
        .iter()
        .map(|&m| signed_circ_diff_min(m, mean_m))
        .collect();
    let med_offset = crate::median_of(&unwrapped)?;
    Some((mean_m + med_offset).rem_euclid(1440.0))
}

/// Compute the adaptive bedtime window from habitual midpoint, sleep need, and debt.
pub fn adaptive_bedtime_window(
    habitual_midpoint_min: f64,
    sleep_need_h: f64,
    sleep_debt_min: Option<f64>,
) -> Value {
    let need_h = sleep_need_h.clamp(7.0, 9.0);
    let need_min = need_h * 60.0;
    let debt = sleep_debt_min.unwrap_or(0.0).max(0.0);
    // Gentle shift earlier when 14-day sleep debt rises above 60 min (max 60 min earlier).
    let raw_shift = if debt <= 60.0 {
        0.0
    } else {
        ((debt - 60.0) / 6.0).min(MAX_DEBT_SHIFT_MIN)
    };
    let debt_shift_min = (raw_shift / 5.0).round() * 5.0;

    let center_min = round_to_5min(habitual_midpoint_min - need_min / 2.0 - debt_shift_min);
    let start_min = round_to_5min(center_min - BEDTIME_WINDOW_HALF_MIN);
    let end_min = round_to_5min(center_min + BEDTIME_WINDOW_HALF_MIN);
    let target_wake_min = round_to_5min(center_min + need_min);

    let need_total_min = need_min.round() as i64;
    let need_str = match (need_total_min / 60, need_total_min % 60) {
        (h, 0) => format!("{h}h"),
        (h, m) => format!("{h}h {m:02}m"),
    };
    let mut reason = format!(
        "Anchored to your {} midpoint and {need_str} sleep need",
        format_hm(habitual_midpoint_min)
    );
    if debt_shift_min > 0.0 {
        let dm = debt.round() as i64;
        let debt_str = if dm >= 60 {
            format!("{}h {}m", dm / 60, dm % 60)
        } else {
            format!("{dm}m")
        };
        reason.push_str(&format!(
            ", shifted {:.0} min earlier to ease {debt_str} sleep debt",
            debt_shift_min
        ));
    }
    reason.push('.');

    json!({
        "available": true,
        "start_hm": format_hm(start_min),
        "end_hm": format_hm(end_min),
        "center_hm": format_hm(center_min),
        "target_wake_hm": format_hm(target_wake_min),
        "sleep_need_h": (need_h * 100.0).round() / 100.0,
        "debt_shift_min": debt_shift_min as i64,
        "reason": reason,
    })
}

/// Compute the full `"circadian"` summary JSON payload.
pub fn build(inputs: &Inputs) -> Value {
    let offset_s = crate::offset_seconds(inputs.tz);
    let primary = primary_main_nights(inputs.nights);
    let Some(latest) = primary.last() else {
        return unavailable_json();
    };
    let anchor_day = latest.wake_day;
    let window_start = anchor_day - WINDOW_DAYS + 1;

    // 1. Sleep Regularity Index (SRI) across the rolling 14-day window + 14-day trend.
    let valid_days: BTreeSet<i64> = primary
        .iter()
        .filter(|n| n.wake_day >= window_start - WINDOW_DAYS && n.wake_day <= anchor_day)
        .map(|n| n.wake_day)
        .collect();
    let mut day_masks: BTreeMap<i64, Vec<bool>> = BTreeMap::new();
    for &d in &valid_days {
        day_masks.insert(d, day_sleep_mask(d, offset_s, inputs.all_sleep_windows));
    }
    let current_sri = compute_sri_in_window(&day_masks, window_start, anchor_day);
    let mut sri_history = Vec::new();
    for d in window_start..=anchor_day {
        if let Some((score, pairs)) = compute_sri_in_window(&day_masks, d - WINDOW_DAYS + 1, d) {
            let rounded = score.round();
            sri_history.push(json!({
                "date": format_day(d),
                "score": rounded,
                "grade": grade(rounded),
                "pairs": pairs,
            }));
        }
    }
    let sri_json = match current_sri {
        Some((score, pairs)) => {
            let rounded = score.round();
            json!({
                "available": true,
                "score": rounded,
                "grade": grade(rounded),
                "pairs": pairs,
                "min_pairs": MIN_SRI_PAIRS,
                "resolution_min": EPOCH_MINUTES,
                "history": sri_history,
            })
        }
        None => {
            let pairs = (window_start..anchor_day)
                .filter(|d| day_masks.contains_key(d) && day_masks.contains_key(&(d + 1)))
                .count();
            json!({
                "available": false,
                "score": Value::Null,
                "grade": Value::Null,
                "pairs": pairs,
                "min_pairs": MIN_SRI_PAIRS,
                "resolution_min": EPOCH_MINUTES,
                "history": [],
            })
        }
    };

    // 2. Trailing 14-day nights + schedule bars + circular consistency + social jetlag.
    let window_nights: Vec<&NightTiming> = primary
        .iter()
        .copied()
        .filter(|n| n.wake_day >= window_start && n.wake_day <= anchor_day)
        .collect();

    let mut schedule = Vec::with_capacity(window_nights.len());
    let mut starts_min = Vec::new();
    let mut ends_min = Vec::new();
    let mut mids_min = Vec::new();
    let mut weekday_mids = Vec::new();
    let mut weekend_mids = Vec::new();
    let mut non_rest_mids = Vec::new();

    for n in &window_nights {
        let s_min = local_minute_of_day(n.start_unix, offset_s);
        let e_min = local_minute_of_day(n.end_unix, offset_s);
        let mid_unix = (n.start_unix + n.end_unix) / 2.0;
        let m_min = local_minute_of_day(mid_unix, offset_s);
        let dur_h = (n.end_unix - n.start_unix) / 3600.0;
        let weekend = is_weekend_wake(n.wake_day);
        let start_h = nocturnal_start_hour(s_min);
        let end_h = start_h + dur_h;

        starts_min.push(s_min);
        ends_min.push(e_min);
        mids_min.push(m_min);
        if !n.is_rest_day {
            non_rest_mids.push(m_min);
            if weekend {
                weekend_mids.push(m_min);
            } else {
                weekday_mids.push(m_min);
            }
        }

        schedule.push(json!({
            "date": n.wake_ymd,
            "start_hm": format_hm(s_min),
            "end_hm": format_hm(e_min),
            "start_hour": (start_h * 100.0).round() / 100.0,
            "end_hour": (end_h * 100.0).round() / 100.0,
            "midpoint_hm": format_hm(m_min),
            "duration_h": (dur_h * 10.0).round() / 10.0,
            "is_weekend": weekend,
            "is_rest_day": n.is_rest_day,
        }));
    }

    let consistency_json = if window_nights.len() >= MIN_CONSISTENCY_NIGHTS {
        let (mid_mean, _) = circular_stats_min(&mids_min).unwrap();
        let (bed_mean, bed_sd) = circular_stats_min(&starts_min).unwrap();
        let (wake_mean, wake_sd) = circular_stats_min(&ends_min).unwrap();
        let wd_mid = (weekday_mids.len() >= MIN_WEEKDAY_NIGHTS)
            .then(|| circular_stats_min(&weekday_mids).map(|(m, _)| m))
            .flatten();
        let we_mid = (weekend_mids.len() >= MIN_WEEKEND_NIGHTS)
            .then(|| circular_stats_min(&weekend_mids).map(|(m, _)| m))
            .flatten();
        let sjl = match (we_mid, wd_mid) {
            (Some(we), Some(wd)) => Some(signed_circ_diff_min(we, wd).round()),
            _ => None,
        };
        json!({
            "available": true,
            "midpoint_hm": format_hm(mid_mean),
            "midpoint_min": mid_mean.round() as i64,
            "bedtime_mean_hm": format_hm(bed_mean),
            "bedtime_sd_min": bed_sd.round() as i64,
            "wake_mean_hm": format_hm(wake_mean),
            "wake_sd_min": wake_sd.round() as i64,
            "weekday_midpoint_hm": wd_mid.map(format_hm),
            "weekend_midpoint_hm": we_mid.map(format_hm),
            "weekday_count": weekday_mids.len(),
            "weekend_count": weekend_mids.len(),
            "social_jetlag_min": sjl.map(|v| v as i64),
            "social_jetlag_abs_min": sjl.map(|v| v.abs() as i64),
        })
    } else {
        json!({
            "available": false,
            "midpoint_hm": Value::Null,
            "midpoint_min": Value::Null,
            "bedtime_mean_hm": Value::Null,
            "bedtime_sd_min": Value::Null,
            "wake_mean_hm": Value::Null,
            "wake_sd_min": Value::Null,
            "weekday_midpoint_hm": Value::Null,
            "weekend_midpoint_hm": Value::Null,
            "weekday_count": weekday_mids.len(),
            "weekend_count": weekend_mids.len(),
            "social_jetlag_min": Value::Null,
            "social_jetlag_abs_min": Value::Null,
        })
    };

    // 3. Nocturnal skin-temperature nadir (circadian phase proxy).
    let mut nadir_points: Vec<(i64, String, f64, f64)> = Vec::new();
    for n in &window_nights {
        if let Some((min_of_day, temp_c)) = estimate_temp_nadir(n, offset_s) {
            nadir_points.push((n.wake_day, n.wake_ymd.clone(), min_of_day, temp_c));
        }
    }
    let temp_nadir_json = if nadir_points.len() >= MIN_NADIR_NIGHTS {
        let mins: Vec<f64> = nadir_points.iter().map(|p| p.2).collect();
        let median_min = circular_median_min(&mins).unwrap();
        let drift_min = if nadir_points.len() >= MIN_NADIR_DRIFT_NIGHTS {
            let split = nadir_points.len() / 2;
            let first_half: Vec<f64> = nadir_points[..split].iter().map(|p| p.2).collect();
            let second_half: Vec<f64> = nadir_points[split..].iter().map(|p| p.2).collect();
            match (
                circular_median_min(&second_half),
                circular_median_min(&first_half),
            ) {
                (Some(late), Some(early)) => Some(signed_circ_diff_min(late, early).round() as i64),
                _ => None,
            }
        } else {
            None
        };
        let history: Vec<Value> = nadir_points
            .iter()
            .map(|(_, ymd, m, c)| {
                json!({
                    "date": ymd,
                    "hm": format_hm(*m),
                    "minute_of_day": m.round() as i64,
                    "temp_c": c,
                })
            })
            .collect();
        json!({
            "available": true,
            "median_hm": format_hm(median_min),
            "median_min": median_min.round() as i64,
            "drift_min": drift_min,
            "valid_nights": nadir_points.len(),
            "min_nights": MIN_NADIR_NIGHTS,
            "note": "Circadian phase proxy from smoothed nocturnal skin temperature (sleep_temp_event).",
            "history": history,
        })
    } else {
        json!({
            "available": false,
            "median_hm": Value::Null,
            "median_min": Value::Null,
            "drift_min": Value::Null,
            "valid_nights": nadir_points.len(),
            "min_nights": MIN_NADIR_NIGHTS,
            "note": "Needs at least 3 nights with nocturnal skin-temperature coverage (sleep_temp_event).",
            "history": [],
        })
    };

    // 4. Adaptive bedtime window (prefers non-rest habitual midpoint when >= 3 non-rest nights).
    let anchor_mids = if non_rest_mids.len() >= MIN_CONSISTENCY_NIGHTS {
        &non_rest_mids
    } else {
        &mids_min
    };
    let bedtime_window_json = if anchor_mids.len() >= MIN_CONSISTENCY_NIGHTS {
        let (habitual_mid, _) = circular_stats_min(anchor_mids).unwrap();
        adaptive_bedtime_window(habitual_mid, inputs.sleep_need_h, inputs.sleep_debt_min)
    } else {
        json!({
            "available": false,
            "start_hm": Value::Null,
            "end_hm": Value::Null,
            "center_hm": Value::Null,
            "target_wake_hm": Value::Null,
            "sleep_need_h": (inputs.sleep_need_h.clamp(7.0, 9.0) * 100.0).round() / 100.0,
            "debt_shift_min": 0,
            "reason": "Needs at least 3 nights to personalize your bedtime window.",
        })
    };

    let available = current_sri.is_some() || window_nights.len() >= MIN_CONSISTENCY_NIGHTS;
    json!({
        "available": available,
        "window_days": WINDOW_DAYS,
        "nights_count": window_nights.len(),
        "sri": sri_json,
        "consistency": consistency_json,
        "temp_nadir": temp_nadir_json,
        "bedtime_window": bedtime_window_json,
        "schedule": schedule,
    })
}

fn unavailable_json() -> Value {
    json!({
        "available": false,
        "window_days": WINDOW_DAYS,
        "nights_count": 0,
        "sri": {
            "available": false,
            "score": Value::Null,
            "grade": Value::Null,
            "pairs": 0,
            "min_pairs": MIN_SRI_PAIRS,
            "resolution_min": EPOCH_MINUTES,
            "history": [],
        },
        "consistency": {
            "available": false,
            "midpoint_hm": Value::Null,
            "midpoint_min": Value::Null,
            "bedtime_mean_hm": Value::Null,
            "bedtime_sd_min": Value::Null,
            "wake_mean_hm": Value::Null,
            "wake_sd_min": Value::Null,
            "weekday_midpoint_hm": Value::Null,
            "weekend_midpoint_hm": Value::Null,
            "weekday_count": 0,
            "weekend_count": 0,
            "social_jetlag_min": Value::Null,
            "social_jetlag_abs_min": Value::Null,
        },
        "temp_nadir": {
            "available": false,
            "median_hm": Value::Null,
            "median_min": Value::Null,
            "drift_min": Value::Null,
            "valid_nights": 0,
            "min_nights": MIN_NADIR_NIGHTS,
            "note": "Needs at least 3 nights with nocturnal skin-temperature coverage (sleep_temp_event).",
            "history": [],
        },
        "bedtime_window": {
            "available": false,
            "start_hm": Value::Null,
            "end_hm": Value::Null,
            "center_hm": Value::Null,
            "target_wake_hm": Value::Null,
            "sleep_need_h": 8.0,
            "debt_shift_min": 0,
            "reason": "Needs at least 3 nights to personalize your bedtime window.",
        },
        "schedule": [],
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::days_from_civil;

    fn make_night(day: i64, start_h: f64, dur_h: f64, rest: bool) -> NightTiming {
        // start_h may be negative relative to wake_day midnight (e.g. -1.0 = 23:00 previous evening).
        let start_unix = (day * 86_400) as f64 + start_h * 3600.0;
        let end_unix = start_unix + dur_h * 3600.0;
        NightTiming {
            wake_day: day,
            wake_ymd: format_day(day),
            start_unix,
            end_unix,
            temp_t_unix: Vec::new(),
            is_rest_day: rest,
        }
    }

    #[test]
    fn identical_schedule_scores_sri_100_and_shifted_schedule_is_lower() {
        let base_day = days_from_civil(2026, 9, 1);
        let regular: Vec<NightTiming> = (0..10)
            .map(|i| make_night(base_day + i, -1.0, 8.0, false)) // 23:00 -> 07:00 every night
            .collect();
        let regular_windows: Vec<(f64, f64)> =
            regular.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out_reg = build(&Inputs {
            tz: 0.0,
            nights: &regular,
            all_sleep_windows: &regular_windows,
            sleep_debt_min: Some(0.0),
            sleep_need_h: 8.0,
        });
        assert_eq!(out_reg["sri"]["available"], true);
        assert_eq!(out_reg["sri"]["score"], 100.0);
        assert_eq!(out_reg["sri"]["grade"], "S");

        // Alternating 23:00-07:00 and 02:00-10:00 (3h shift every day -> 6h differ out of 24h = 75%).
        let shifted: Vec<NightTiming> = (0..10)
            .map(|i| {
                let start_h = if i % 2 == 0 { -1.0 } else { 2.0 };
                make_night(base_day + i, start_h, 8.0, false)
            })
            .collect();
        let shifted_windows: Vec<(f64, f64)> =
            shifted.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out_shift = build(&Inputs {
            tz: 0.0,
            nights: &shifted,
            all_sleep_windows: &shifted_windows,
            sleep_debt_min: Some(0.0),
            sleep_need_h: 8.0,
        });
        let score = out_shift["sri"]["score"].as_f64().unwrap();
        assert!((score - 75.0).abs() <= 1.0, "expected ~75, got {score}");
        assert!(score < 100.0);
    }

    #[test]
    fn circular_midpoint_and_social_jetlag_cross_midnight_cleanly() {
        // 23:45 (1425) and 00:15 (15) -> mean 00:00, SD ~15 min.
        let (mean_m, sd_m) = circular_stats_min(&[1425.0, 15.0]).unwrap();
        assert!(signed_circ_diff_min(mean_m, 0.0).abs() < 0.5, "mean={mean_m}");
        assert!((sd_m - 15.0).abs() < 1.0, "sd={sd_m}");

        // 2026-09-07 is Monday (weekday), 2026-09-12 is Saturday (weekend), 2026-09-13 is Sunday (weekend).
        let mon = days_from_civil(2026, 9, 7);
        assert!(!is_weekend_wake(mon));
        assert!(is_weekend_wake(mon + 5)); // Sat wake (Fri night)
        assert!(is_weekend_wake(mon + 6)); // Sun wake (Sat night)

        let mut nights = Vec::new();
        for d in 0..14 {
            let day = mon + d;
            // Weekday: 23:00–07:00 (midpoint 03:00)
            // Weekend: 01:00–09:00 (midpoint 05:00) -> social jetlag = +120 min
            let start_h = if is_weekend_wake(day) { 1.0 } else { -1.0 };
            nights.push(make_night(day, start_h, 8.0, false));
        }
        let windows: Vec<(f64, f64)> = nights.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out = build(&Inputs {
            tz: 0.0,
            nights: &nights,
            all_sleep_windows: &windows,
            sleep_debt_min: Some(0.0),
            sleep_need_h: 8.0,
        });
        assert_eq!(out["consistency"]["weekday_midpoint_hm"], "03:00");
        assert_eq!(out["consistency"]["weekend_midpoint_hm"], "05:00");
        assert_eq!(out["consistency"]["social_jetlag_min"], 120);
        assert_eq!(out["consistency"]["social_jetlag_abs_min"], 120);
    }

    #[test]
    fn insufficient_pairs_reports_sri_unavailable() {
        let base_day = days_from_civil(2026, 9, 1);
        let nights: Vec<NightTiming> = (0..4)
            .map(|i| make_night(base_day + i, -1.0, 8.0, false))
            .collect();
        let windows: Vec<(f64, f64)> = nights.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out = build(&Inputs {
            tz: 0.0,
            nights: &nights,
            all_sleep_windows: &windows,
            sleep_debt_min: None,
            sleep_need_h: 8.0,
        });
        assert_eq!(out["sri"]["available"], false);
        assert_eq!(out["sri"]["pairs"], 3);
        assert!(out["sri"]["score"].is_null());
        // Consistency still works with 4 nights (>= 3).
        assert_eq!(out["consistency"]["available"], true);
    }

    #[test]
    fn temp_nadir_finds_smoothed_minimum_and_tracks_drift() {
        let base_day = days_from_civil(2026, 9, 1);
        let mut nights = Vec::new();
        for i in 0..6 {
            let mut n = make_night(base_day + i, -1.0, 8.0, false); // 23:00 to 07:00
            // First 3 nights nadir at 03:30 (270 min into night), last 3 nights at 04:30 (330 min).
            let target_offset_min = if i < 3 { 270.0 } else { 330.0 };
            for m in (0..=480).step_by(5) {
                let dt_h = (m as f64 - target_offset_min) / 60.0;
                // Smooth parabola centered at target_offset_min, min 34.4 °C.
                let temp = 34.4 + 0.12 * dt_h * dt_h;
                // Add a tiny spike right at minute 5 (edge) that trimming should ignore.
                let temp = if m == 5 { 33.8 } else { temp };
                n.temp_t_unix.push((n.start_unix + m as f64 * 60.0, temp));
            }
            nights.push(n);
        }
        let windows: Vec<(f64, f64)> = nights.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out = build(&Inputs {
            tz: 0.0,
            nights: &nights,
            all_sleep_windows: &windows,
            sleep_debt_min: None,
            sleep_need_h: 8.0,
        });
        assert_eq!(out["temp_nadir"]["available"], true);
        assert_eq!(out["temp_nadir"]["valid_nights"], 6);
        let drift = out["temp_nadir"]["drift_min"].as_i64().unwrap();
        assert!((drift - 60).abs() <= 10, "expected ~+60 min drift, got {drift}");
        let med_min = out["temp_nadir"]["median_min"].as_i64().unwrap();
        // Midpoint between 03:30 (210) and 04:30 (270) is 04:00 (240).
        assert!((med_min - 240).abs() <= 10, "expected ~240 (04:00), got {med_min}");
    }

    #[test]
    fn adaptive_bedtime_window_shifts_earlier_with_sleep_debt() {
        // Habitual midpoint 03:00 (180 min), 8h need -> center 23:00 (1380 min), window 22:40–23:25.
        let rested = adaptive_bedtime_window(180.0, 8.0, Some(0.0));
        assert_eq!(rested["center_hm"], "23:00");
        assert_eq!(rested["debt_shift_min"], 0);
        assert_eq!(rested["target_wake_hm"], "07:00");

        // 420 min (7h) debt -> max 60 min shift earlier -> center 22:00, wake 06:00.
        let indebted = adaptive_bedtime_window(180.0, 8.0, Some(420.0));
        assert_eq!(indebted["center_hm"], "22:00");
        assert_eq!(indebted["debt_shift_min"], 60);
        assert_eq!(indebted["target_wake_hm"], "06:00");
        assert!(indebted["reason"].as_str().unwrap().contains("earlier"));

        // Clamps sleep need to 7–9 h.
        let clamped = adaptive_bedtime_window(180.0, 5.0, None);
        assert_eq!(clamped["sleep_need_h"], 7.0);
    }

    #[test]
    fn adaptive_bedtime_excludes_rest_days_when_enough_regular_nights() {
        let base_day = days_from_civil(2026, 9, 1);
        let mut nights: Vec<NightTiming> = (0..5)
            .map(|i| make_night(base_day + i, -1.0, 8.0, false)) // 23:00–07:00 (mid 03:00)
            .collect();
        // Sick rest days with late chaotic sleep (03:00–13:00, mid 08:00)
        nights.push(make_night(base_day + 5, 3.0, 10.0, true));
        nights.push(make_night(base_day + 6, 3.0, 10.0, true));
        let windows: Vec<(f64, f64)> = nights.iter().map(|n| (n.start_unix, n.end_unix)).collect();
        let out = build(&Inputs {
            tz: 0.0,
            nights: &nights,
            all_sleep_windows: &windows,
            sleep_debt_min: Some(0.0),
            sleep_need_h: 8.0,
        });
        assert_eq!(out["bedtime_window"]["center_hm"], "23:00");
    }
}
