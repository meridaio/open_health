//! Runs our own sleep stager ([`oura_sleep`]) on the ring's overnight events.
//!
//! Both clients get the result through `build_summary`, so the iPhone app needs no model
//! runtime and the dashboard needs no Python. The night's window is taken as given: this
//! module never moves a bedtime.
//!
//! | input | ring event | use |
//! |---|---|---|
//! | beats | `ibi_and_amplitude_event` (0x60) | six intervals ending at the event time |
//! | beats | `green_ibi_quality_event` (0x80) | only when 0x60 covers less of the night |
//! | motion | `sleep_acm_period` (0x72) | one 30 s window ending at the event time |

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

/// `staging_source` of these hypnograms.
pub const SOURCE: &str = "open_sleep";
const EPOCH_DS: i64 = 300;

/// The raw streams of one night, on the ring's own decisecond clock.
#[derive(Default)]
pub struct Streams {
    ibi: Vec<(i64, Vec<f64>)>,
    green: Vec<(i64, Vec<f64>)>,
    motion: Vec<(i64, [f64; 6])>,
}

impl Streams {
    /// Take the event if it is one the stager reads.
    pub fn push(&mut self, name: &str, ds: i64, v: &Value) {
        let numbers = |key: &str| -> Vec<f64> { v[key].as_array().map_or(Vec::new(), |a| a.iter().filter_map(Value::as_f64).collect()) };
        match name {
            "ibi_and_amplitude_event" => self.ibi.push((ds, numbers("ibi_ms"))),
            "green_ibi_quality_event" => {
                // a beat the firmware did not accept keeps its place in time but is unusable
                let quality = numbers("quality");
                let ibi = numbers("ibi_ms").into_iter().enumerate();
                self.green.push((ds, ibi.map(|(i, ms)| if quality.get(i) == Some(&1.0) { ms } else { -ms }).collect()));
            }
            "sleep_acm_period" => {
                // the ring packs angle first, the stager wants movement (MAD) first
                if let [a0, a1, a2, m0, m1, m2] = numbers("acm_mad")[..] {
                    self.motion.push((ds, [m0, m1, m2, a0, a1, a2]));
                }
            }
            _ => {}
        }
    }

    /// `(midpoint_s, interval_ms)` from the start of the night. An event carries the
    /// intervals that lead up to its timestamp, so beats are laid out backwards from it.
    fn beats(packets: &[(i64, Vec<f64>)], start_ds: i64) -> Vec<(f64, f64)> {
        let mut out = Vec::new();
        for (ds, ibis) in packets {
            let mut end = (ds - start_ds) as f64 / 10.0;
            for &ms in ibis.iter().rev() {
                let start = end - ms.abs() / 1000.0;
                if ms > 0.0 {
                    out.push(((start + end) / 2.0, ms));
                }
                end = start;
            }
        }
        out.sort_by(|a, b| a.0.total_cmp(&b.0));
        // Duplicate or re-synced packets can repeat the same beat; drop identical timestamps
        // so they neither inflate pulse coverage nor create zero-gap beat-to-beat diffs.
        out.dedup_by(|b, a| (b.0 - a.0).abs() < 1e-3);
        out
    }

    fn night(&self, start_ds: i64, end_ds: i64, age: f64) -> oura_sleep::Night {
        let epochs = ((end_ds - start_ds) as f64 / EPOCH_DS as f64).round().max(0.0) as usize;
        let mut motion = vec![None; epochs];
        for (ds, m) in &self.motion {
            // the window ends at the event time: its middle is 15 s earlier
            let at = (ds - EPOCH_DS / 2 - start_ds).div_euclid(EPOCH_DS);
            if let Some(slot) = usize::try_from(at).ok().and_then(|i| motion.get_mut(i)) {
                *slot = Some(*m);
            }
        }
        let (ibi, green) = (Self::beats(&self.ibi, start_ds), Self::beats(&self.green, start_ds));
        let total = |b: &[(f64, f64)]| b.iter().map(|b| b.1).sum::<f64>();
        let beats = if total(&green) > total(&ibi) { green } else { ibi };
        oura_sleep::Night { epochs, beats, motion, age: Some(age) }
    }
}

/// Stagings already computed, kept next to the database so opening the app does not
/// re-run the network over every past night.
pub struct Cache {
    path: PathBuf,
    entries: HashMap<String, Value>,
    /// Entries asked for since the cache was opened; `save` drops the rest.
    used: HashSet<String>,
    dirty: bool,
}

impl Cache {
    pub fn open(db: &Path) -> Self {
        let path = db.with_file_name("open_sleep_cache.json");
        let stored: Option<Value> = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok());
        let entries = stored
            .filter(|v| v["model"] == oura_sleep::MODEL)
            .and_then(|v| v["nights"].as_object().cloned())
            .map(|m| m.into_iter().collect())
            .unwrap_or_default();
        Cache { path, entries, used: HashSet::new(), dirty: false }
    }

    /// Call once every night has been staged: entries no night asked for belong to an
    /// edited window or to a night that a later sync extended, and are dropped.
    /// Best effort: a read-only folder only costs the time to stage again.
    pub fn save(&mut self) {
        let stored = self.entries.len();
        let used = &self.used;
        self.entries.retain(|k, _| used.contains(k));
        self.dirty |= self.entries.len() != stored;
        if self.dirty {
            static TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let body = json!({ "model": oura_sleep::MODEL, "nights": self.entries }).to_string();
            let seq = TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let tmp = self.path.with_extension(format!("json.{}.{seq}.tmp", std::process::id()));
            if std::fs::write(&tmp, body).is_ok() {
                if std::fs::rename(&tmp, &self.path).is_err() {
                    let _ = std::fs::remove_file(&tmp);
                }
            } else {
                let _ = std::fs::remove_file(&tmp);
            }
        }
    }

    /// Stage one night, or `None` when the ring recorded too little pulse to try.
    pub fn stage(&mut self, streams: &Streams, start_ds: i64, end_ds: i64, captured_unix: i64, age: f64) -> Option<Value> {
        let night = streams.night(start_ds, end_ds, age);
        let key = format!("{start_ds}:{end_ds}:{captured_unix}:{:016x}", night.fingerprint());
        self.used.insert(key.clone());
        if let Some(hit) = self.entries.get(&key) {
            return (!hit.is_null()).then(|| hit.clone());
        }
        let result = oura_sleep::stage(&night).map(|s| hypnogram(&s, start_ds, end_ds, captured_unix));
        self.entries.insert(key, result.clone().unwrap_or(Value::Null));
        self.dirty = true;
        result
    }
}

/// How closely our stages follow Oura's own for the same night, epoch by epoch. Both
/// tile the night window, so epochs are matched by their place in it.
pub fn agreement(ours: &Value, oura: &Value) -> Value {
    let codes = |v: &Value| -> Vec<i64> { v["stages"].as_array().map_or(Vec::new(), |a| a.iter().filter_map(Value::as_i64).collect()) };
    let (a, b) = (codes(ours), codes(oura));
    if a.is_empty() || b.is_empty() {
        return Value::Null;
    }
    let pairs = a.iter().enumerate().map(|(i, &x)| (x, b[((2 * i + 1) * b.len() / (2 * a.len())).min(b.len() - 1)]));
    let (same, all) = pairs.filter(|(_, y)| (1..=4).contains(y)).fold((0u32, 0u32), |(s, n), (x, y)| (s + u32::from(x == y), n + 1));
    if all == 0 {
        return Value::Null;
    }
    json!({ "source": oura["source"], "agreement_pct": (f64::from(same) / f64::from(all) * 100.0).round() })
}

/// The JSON shape every staging source uses.
fn hypnogram(s: &oura_sleep::Staging, start_ds: i64, end_ds: i64, captured_unix: i64) -> Value {
    let n = s.stages.len() as f64;
    let count = |code: i64| s.stages.iter().filter(|&&c| c == code).count() as f64;
    let pct = |x: f64| (x / n * 100.0).round();
    let asleep = n - count(4);
    json!({
        "start_ds": start_ds,
        "end_ds": end_ds,
        "captured_unix": captured_unix,
        "epochs": s.stages.len(),
        "in_bed_min": n * 0.5,
        "asleep_min": asleep * 0.5,
        "efficiency_pct": pct(asleep),
        "deep_pct": pct(count(1)),
        "light_pct": pct(count(2)),
        "rem_pct": pct(count(3)),
        "wake_pct": pct(count(4)),
        "confidence_pct": (s.confidence * 100.0).round(),
        "source": SOURCE,
        "stages": s.stages,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn beats_are_laid_out_backwards_from_the_event_time() {
        let beats = Streams::beats(&[(1000 + 60, vec![1000.0, -900.0, 2000.0])], 1000);
        // the packet ends 6 s in: 2 s beat, a rejected 0.9 s beat, then a 1 s beat
        assert_eq!(beats.len(), 2);
        assert!((beats[0].0 - 2.6).abs() < 1e-9 && beats[0].1 == 1000.0);
        assert!((beats[1].0 - 5.0).abs() < 1e-9 && beats[1].1 == 2000.0);
    }

    #[test]
    fn motion_lands_in_the_epoch_it_measured_and_is_reordered() {
        let mut s = Streams::default();
        s.push("sleep_acm_period", 1600, &json!({ "acm_mad": [1.0, 2.0, 3.0, 0.1, 0.2, 0.3] }));
        let night = s.night(1000, 1000 + 10 * EPOCH_DS, 40.0);
        assert_eq!(night.epochs, 10);
        assert_eq!(night.motion[1], Some([0.1, 0.2, 0.3, 1.0, 2.0, 3.0]));
        assert_eq!(night.motion.iter().flatten().count(), 1);
    }

    #[test]
    fn rejected_green_beats_are_dropped_and_the_fuller_stream_wins() {
        let mut s = Streams::default();
        s.push("ibi_and_amplitude_event", 1100, &json!({ "ibi_ms": [1000] }));
        s.push("green_ibi_quality_event", 1100, &json!({ "ibi_ms": [900, 950, 980], "quality": [1, 0, 1] }));
        let beats = s.night(1000, 4000, 40.0).beats;
        assert_eq!(beats.iter().map(|b| b.1).collect::<Vec<_>>(), vec![900.0, 980.0]);
    }

    #[test]
    fn duplicate_beat_packets_are_deduplicated() {
        let packet = (1000 + 60, vec![1000.0, 950.0, 1050.0]);
        let beats = Streams::beats(&[packet.clone(), packet], 1000);
        assert_eq!(beats.len(), 3);
        assert_eq!(beats.iter().map(|b| b.1).collect::<Vec<_>>(), vec![1000.0, 950.0, 1050.0]);
    }

    #[test]
    fn cache_keeps_every_current_night_and_drops_superseded_ones() {
        let dir = std::env::temp_dir().join(format!("oura-open-staging-cache-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("night.db");
        let _ = std::fs::remove_file(dir.join("open_sleep_cache.json"));
        let streams = Streams::default();
        // one summary build: open, stage every night, save; returns the stored windows
        let build = |nights: &[(i64, i64, i64)]| -> Vec<String> {
            let mut cache = Cache::open(&db);
            for &(start, epochs, captured) in nights {
                assert!(cache.stage(&streams, start, start + epochs * EPOCH_DS, captured, 40.0).is_none());
            }
            cache.save();
            let mut keys: Vec<String> = Cache::open(&db).entries.into_keys().map(|k| k.rsplit_once(':').unwrap().0.to_string()).collect();
            keys.sort();
            keys
        };

        // two ring boots that share a relative start_ds do not evict each other
        let (a, b) = ((1000, 5, 1_700_000_000), (1000, 5, 1_700_500_000));
        assert_eq!(build(&[a, b]), ["1000:2500:1700000000", "1000:2500:1700500000"]);
        // an edited window replaces only its own night
        assert_eq!(build(&[(1000, 6, 1_700_000_000), b]), ["1000:2500:1700500000", "1000:2800:1700000000"]);
        // a later sync that extends the night also moves its captured_unix
        assert_eq!(build(&[(1000, 7, 1_700_003_600), b]), ["1000:2500:1700500000", "1000:3100:1700003600"]);
        // a night that is gone is dropped even when nothing new was staged
        assert_eq!(build(&[b]), ["1000:2500:1700500000"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn agreement_counts_matching_epochs_and_skips_unknown_ones() {
        let ours = json!({ "stages": [2, 2, 1, 4] });
        assert_eq!(agreement(&ours, &json!({ "source": "ring", "stages": [2, 3, 1, 0] }))["agreement_pct"], 67.0);
        assert!(agreement(&ours, &json!({ "stages": [] })).is_null());
    }
}
