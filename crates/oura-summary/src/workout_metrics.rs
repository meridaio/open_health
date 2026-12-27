//! Ring vitals aggregated over a user-logged workout window `[start_unix, end_unix]`.
//!
//! Used by the iOS app (via `oura-core::workout_ring_metrics_json`) to overlay the
//! ring's decoded heart rate, METs, active calories, and skin temperature onto GPS
//! runs and ring-only swims once the ring syncs.

use std::collections::BTreeMap;
use std::path::Path;

use anyhow::{Context, Result};
use oura_store::storage::Store;
use serde_json::{json, Value};

use crate::ring_time::RingClock;

const MIN_BPM: f64 = 30.0;
const MAX_BPM: f64 = 240.0;
const MIN_TEMP_C: f64 = 20.0;
const MAX_TEMP_C: f64 = 45.0;

/// Compute ring-derived HR, MET, active kcal, and skin temperature metrics across
/// `[start_unix, end_unix]` (UTC epoch seconds).
pub fn workout_ring_metrics(db: &Path, start_unix: f64, end_unix: f64) -> Result<Value> {
    anyhow::ensure!(
        start_unix.is_finite() && end_unix.is_finite() && end_unix > start_unix,
        "end_unix must be greater than start_unix"
    );

    let store = Store::open_read_only(db).context("opening DB")?;
    let events = store.decoded_events().context("reading events")?;
    let demo = crate::read_profile(db);

    if events.is_empty() {
        return Ok(empty_metrics(start_unix, end_unix));
    }

    let clock = RingClock::from_events(&events);

    // 1-minute buckets for HR sparkline & coverage calculation.
    let mut hr_by_min: BTreeMap<i64, Vec<f64>> = BTreeMap::new();
    let mut all_hr: Vec<f64> = Vec::new();
    let mut met_by_min: BTreeMap<i64, f64> = BTreeMap::new();
    let mut temps: Vec<f64> = Vec::new();

    for (ds, tag, jstr, cu) in &events {
        let name = oura_protocol::events::event_name(*tag);
        match name {
            "green_ibi_quality_event" | "hrv_event" => {
                let Ok(v) = serde_json::from_str::<Value>(jstr) else {
                    continue;
                };
                let Some(bpms) = v["hr_bpm"].as_array() else {
                    continue;
                };
                let is_avg = name == "hrv_event";
                let step_ds = if is_avg { crate::hrv_step_ds(&v) } else { 0 };
                for (sample_ds, bpm) in crate::packed_series(*ds, bpms, step_ds) {
                    if !(MIN_BPM..=MAX_BPM).contains(&bpm) {
                        continue;
                    }
                    let resolved = clock.resolve(sample_ds, *cu);
                    if !resolved.source.is_dated() {
                        continue;
                    }
                    let at = resolved.unix;
                    if at >= start_unix && at <= end_unix {
                        all_hr.push(bpm);
                        let min_slot = (at / 60.0).floor() as i64;
                        hr_by_min.entry(min_slot).or_default().push(bpm);
                    }
                }
            }
            "activity_information" if jstr.contains("\"met\"") => {
                let resolved = clock.resolve(*ds, *cu);
                if !resolved.source.is_dated() {
                    continue;
                }
                let Ok(v) = serde_json::from_str::<Value>(jstr) else {
                    continue;
                };
                let Some(met) = v["met"].as_array() else {
                    continue;
                };
                let base_unix = resolved.unix;
                for (i, m) in met.iter().enumerate() {
                    let Some(mv) = m.as_f64() else { continue };
                    if !mv.is_finite() || mv < 0.0 || mv > 30.0 {
                        continue;
                    }
                    let at = base_unix + i as f64 * 60.0;
                    if at >= start_unix && at <= end_unix {
                        let min_slot = (at / 60.0).floor() as i64;
                        met_by_min.insert(min_slot, mv);
                    }
                }
            }
            "temp_event" | "sleep_temp_event" => {
                let resolved = clock.resolve(*ds, *cu);
                if !resolved.source.is_dated() {
                    continue;
                }
                let at = resolved.unix;
                if at < start_unix || at > end_unix {
                    continue;
                }
                let Ok(v) = serde_json::from_str::<Value>(jstr) else {
                    continue;
                };
                if let Some(arr) = v["temps_c"].as_array() {
                    for t in arr.iter().filter_map(|x| x.as_f64()) {
                        if (MIN_TEMP_C..=MAX_TEMP_C).contains(&t) {
                            temps.push(t);
                        }
                    }
                }
            }
            _ => {}
        }
    }

    let duration_min = ((end_unix - start_unix) / 60.0).max(1.0);

    let (hr_avg, hr_min, hr_max) = if all_hr.is_empty() {
        (None, None, None)
    } else {
        let sum: f64 = all_hr.iter().sum();
        let min = all_hr.iter().copied().fold(f64::INFINITY, f64::min);
        let max = all_hr.iter().copied().fold(f64::NEG_INFINITY, f64::max);
        (
            Some(round1(sum / all_hr.len() as f64)),
            Some(round1(min)),
            Some(round1(max)),
        )
    };

    let hr_samples: Vec<[f64; 2]> = hr_by_min
        .iter()
        .map(|(min_slot, vals)| {
            let mean = vals.iter().sum::<f64>() / vals.len() as f64;
            [(*min_slot as f64) * 60.0, round1(mean)]
        })
        .collect();

    let (met_avg, met_max, active_kcal) = if met_by_min.is_empty() {
        (None, None, None)
    } else {
        let vals: Vec<f64> = met_by_min.values().copied().collect();
        let sum: f64 = vals.iter().sum();
        let max = vals.iter().copied().fold(f64::NEG_INFINITY, f64::max);
        let kcal: f64 = vals
            .iter()
            .map(|&mv| (mv - 1.0).max(0.0) * demo.weight_kg / 60.0)
            .sum();
        (
            Some(round2(sum / vals.len() as f64)),
            Some(round2(max)),
            Some(round1(kcal)),
        )
    };

    let met_samples: Vec<[f64; 2]> = met_by_min
        .iter()
        .map(|(min_slot, mv)| [(*min_slot as f64) * 60.0, round2(*mv)])
        .collect();

    let temp_avg_c = if temps.is_empty() {
        None
    } else {
        Some(round2(temps.iter().sum::<f64>() / temps.len() as f64))
    };

    // Coverage counts unique minutes with either an HR reading or a MET sample.
    let mut covered_mins = std::collections::BTreeSet::new();
    for k in hr_by_min.keys() {
        covered_mins.insert(*k);
    }
    for k in met_by_min.keys() {
        covered_mins.insert(*k);
    }
    let coverage_pct = round1(((covered_mins.len() as f64 / duration_min) * 100.0).min(100.0));

    Ok(json!({
        "start_unix": start_unix,
        "end_unix": end_unix,
        "hr_avg": hr_avg,
        "hr_min": hr_min,
        "hr_max": hr_max,
        "hr_count": all_hr.len(),
        "hr_samples": hr_samples,
        "met_avg": met_avg,
        "met_max": met_max,
        "met_samples": met_samples,
        "active_kcal": active_kcal,
        "temp_avg_c": temp_avg_c,
        "coverage_pct": coverage_pct,
    }))
}

fn empty_metrics(start_unix: f64, end_unix: f64) -> Value {
    json!({
        "start_unix": start_unix,
        "end_unix": end_unix,
        "hr_avg": Value::Null,
        "hr_min": Value::Null,
        "hr_max": Value::Null,
        "hr_count": 0,
        "hr_samples": [],
        "met_avg": Value::Null,
        "met_max": Value::Null,
        "met_samples": [],
        "active_kcal": Value::Null,
        "temp_avg_c": Value::Null,
        "coverage_pct": 0.0,
    })
}

fn round1(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

#[cfg(test)]
mod tests {
    use super::*;
    use oura_protocol::events::RingEvent;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_db(label: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        std::env::temp_dir().join(format!("oura_wm_{label}_{nanos}.db"))
    }

    #[test]
    fn aggregates_hr_met_and_temp_inside_window() {
        let path = tmp_db("window");
        let base_unix: i64 = 1_750_000_000;
        {
            let store = Store::open(path.to_str().unwrap()).unwrap();
            let push = |tag: u8, name: &'static str, ds: u32, decoded: Value| {
                store
                    .insert_event(
                        "S1",
                        &RingEvent {
                            tag,
                            name,
                            timestamp: ds,
                            body: vec![0],
                            decoded: Some(decoded),
                        },
                    )
                    .unwrap();
            };

            // Time sync anchor: ring ds 1000 == base_unix
            push(0x42, "time_sync", 1000, json!({ "unix_time": base_unix }));

            // Green IBI quality event at base_unix + 60s (ds = 1600)
            push(
                0x80,
                "green_ibi_quality_event",
                1600,
                json!({ "hr_bpm": [140.0, 150.0, 160.0] }),
            );

            // Out-of-window HR event at base_unix + 3600s should be excluded
            push(
                0x80,
                "green_ibi_quality_event",
                37_000,
                json!({ "hr_bpm": [60.0] }),
            );

            // Activity info (0x50 = 80) starting at base_unix + 60s with 2 minute METs
            push(
                0x50,
                "activity_information",
                1600,
                json!({ "met": [8.0, 10.0] }),
            );

            // Temp event (0x46 = 70) at base_unix + 120s
            push(0x46, "temp_event", 2200, json!({ "temps_c": [35.2, 35.6] }));
        }

        let res = workout_ring_metrics(&path, base_unix as f64, (base_unix + 600) as f64).unwrap();
        assert_eq!(res["hr_avg"].as_f64(), Some(150.0), "{res}");
        assert_eq!(res["hr_min"].as_f64(), Some(140.0));
        assert_eq!(res["hr_max"].as_f64(), Some(160.0));
        assert_eq!(res["hr_count"].as_u64(), Some(3));
        assert_eq!(res["met_avg"].as_f64(), Some(9.0));
        assert_eq!(res["met_max"].as_f64(), Some(10.0));
        assert_eq!(res["temp_avg_c"].as_f64(), Some(35.4));
        assert!(res["active_kcal"].as_f64().unwrap() > 15.0);

        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn skips_undated_unanchored_samples() {
        let path = tmp_db("undated");
        let now_unix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        {
            let store = Store::open(path.to_str().unwrap()).unwrap();
            // Insert HR + MET events with NO time_sync/rtc_beacon anchor (unanchored boot).
            store
                .insert_event(
                    "S1",
                    &RingEvent {
                        tag: 0x80,
                        name: "green_ibi_quality_event",
                        timestamp: 500,
                        body: vec![0],
                        decoded: Some(json!({ "hr_bpm": [165.0, 170.0] })),
                    },
                )
                .unwrap();
            store
                .insert_event(
                    "S1",
                    &RingEvent {
                        tag: 0x50,
                        name: "activity_information",
                        timestamp: 500,
                        body: vec![0],
                        decoded: Some(json!({ "met": [9.0] })),
                    },
                )
                .unwrap();
        }

        // Even though captured_unix is right inside this window, undated samples must be skipped.
        let res =
            workout_ring_metrics(&path, (now_unix - 600) as f64, (now_unix + 600) as f64).unwrap();
        assert_eq!(res["hr_count"].as_u64(), Some(0), "{res}");
        assert!(res["hr_avg"].is_null(), "{res}");
        assert!(res["met_avg"].is_null(), "{res}");

        let _ = std::fs::remove_file(&path);
    }
}
