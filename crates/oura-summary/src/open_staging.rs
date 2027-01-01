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
//! | wake corroboration | `sleep_temp_event` (0x75), `hrv_event` (0x5d), `motion_event` (0x47), `sleep_period_information_2` (0x6a) | distinguishes ring sleep-mode wake pauses from brief asleep PPG dropouts |

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

/// `staging_source` of these hypnograms.
pub const SOURCE: &str = "open_sleep";
const EPOCH_DS: i64 = 300;
/// Cache version tag: invalidates cached stagings whenever weights or post-staging rules change.
const CACHE_REV: &str = "wake-gaps-1";
/// Minimum cleaned beat duration (seconds) inside a 30 s epoch to treat pulse as present.
const MIN_EPOCH_BEAT_S: f64 = 10.0;
/// Minimum contiguous blind stretch (epochs = 5 min) before checking for a nocturnal wake pause.
const MIN_PAUSE_EPOCHS: usize = 10;
/// Maximum isolated pulse blip (epochs = 1 min) bridged inside a pause when nocturnal streams are absent.
const MAX_BRIDGE_EPOCHS: usize = 2;
/// Minimum covered epochs in a night for a nocturnal stream to be considered active on that night.
const MIN_STREAM_EPOCHS: usize = 10;

fn cache_model() -> String {
    format!("{}:{CACHE_REV}", oura_sleep::MODEL)
}

/// The raw streams of one night, on the ring's own decisecond clock.
#[derive(Default)]
pub struct Streams {
    ibi: Vec<(i64, Vec<f64>)>,
    green: Vec<(i64, Vec<f64>)>,
    motion: Vec<(i64, [f64; 6])>,
    /// Expanded timestamps (ds) of valid nocturnal skin-temperature samples (`sleep_temp_event`).
    sleep_temp_ds: Vec<i64>,
    /// `(window_start_ds, window_end_ds)` of valid nocturnal HR/HRV averages (`hrv_event`).
    hrv_windows: Vec<(i64, i64)>,
    /// `(ds, motion_seconds)` from the 24/7 accelerometer (`motion_event`).
    all_day_motion: Vec<(i64, f64)>,
    /// `(ds, sleep_state)` from the ring's own per-window classifier (`sleep_period_information_2`).
    sleep_state: Vec<(i64, i64)>,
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
            "sleep_temp_event" => {
                if let Some(a) = v["temps_c"].as_array() {
                    for (ts, val) in crate::packed_series(ds, a, EPOCH_DS) {
                        if val > 0.0 {
                            self.sleep_temp_ds.push(ts);
                        }
                    }
                }
            }
            "hrv_event" => {
                let step_ds = crate::hrv_step_ds(v);
                for key in ["rmssd_ms", "hr_bpm"] {
                    if let Some(a) = v[key].as_array() {
                        for (ts, val) in crate::packed_series(ds, a, step_ds) {
                            if val > 0.0 {
                                self.hrv_windows.push((ts - step_ds, ts));
                            }
                        }
                    }
                }
            }
            "motion_event" => {
                if let Some(s) = v["motion_seconds"].as_f64() {
                    if s.is_finite() && s >= 0.0 {
                        self.all_day_motion.push((ds, s));
                    }
                }
            }
            "sleep_period_information_2" => {
                if let Some(state) = v["sleep_state"].as_i64() {
                    self.sleep_state.push((ds, state));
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

    /// Epochs that should be forced to Wake (4) because the ring exited nocturnal sleep
    /// recording — either across a gap between merged `bedtime_period`s, or during a
    /// sustained (>= 5 min) corroborated nocturnal-stream pause where `oura_sleep` sees
    /// zeroed inputs and otherwise falls back to its mid-night Light sleep prior.
    fn wake_overrides(&self, night: &oura_sleep::Night, start_ds: i64, bed_gaps: &[(i64, i64)]) -> Vec<bool> {
        let epochs = night.epochs;
        let mut wake = vec![false; epochs];
        if epochs == 0 {
            return wake;
        }

        // 1. Inter-bedtime gaps from merged split nights (matching Oura's NSSA grid).
        for (e, slot) in wake.iter_mut().enumerate() {
            let mid = start_ds + e as i64 * EPOCH_DS + EPOCH_DS / 2;
            if bed_gaps.iter().any(|&(g0, g1)| g0 <= mid && mid < g1) {
                *slot = true;
            }
        }

        // 2. Sustained corroborated nocturnal-recording pauses inside a night window.
        let mut beat_s = vec![0.0f64; epochs];
        for (mid_s, ms) in oura_sleep::features::clean(&night.beats) {
            if mid_s >= 0.0 {
                let e = (mid_s / 30.0).floor() as usize;
                if let Some(slot) = beat_s.get_mut(e) {
                    *slot += ms / 1000.0;
                }
            }
        }
        let has_beats: Vec<bool> = beat_s.iter().map(|&s| s >= MIN_EPOCH_BEAT_S).collect();
        let has_acm: Vec<bool> = night.motion.iter().map(Option::is_some).collect();
        let night_has_acm = has_acm.iter().filter(|&&x| x).count() >= MIN_STREAM_EPOCHS;

        let mut has_temp = vec![false; epochs];
        for &ts in &self.sleep_temp_ds {
            let at = (ts - EPOCH_DS / 2 - start_ds).div_euclid(EPOCH_DS);
            if let Some(slot) = usize::try_from(at).ok().and_then(|i| has_temp.get_mut(i)) {
                *slot = true;
            }
        }
        let night_has_temp = has_temp.iter().filter(|&&x| x).count() >= MIN_STREAM_EPOCHS;

        let mut has_hrv = vec![false; epochs];
        for &(w0, w1) in &self.hrv_windows {
            let first = ((w0 - start_ds - EPOCH_DS / 2).div_euclid(EPOCH_DS) + 1).max(0) as usize;
            let last_incl = (w1 - start_ds - EPOCH_DS / 2).div_euclid(EPOCH_DS);
            if last_incl >= 0 {
                let end = (last_incl as usize + 1).min(epochs);
                if first < end {
                    has_hrv[first..end].fill(true);
                }
            }
        }
        let night_has_hrv = has_hrv.iter().filter(|&&x| x).count() >= MIN_STREAM_EPOCHS;

        // Bridge isolated <= 1 min pulse blips (e.g. periodic daytime 0x80 HR checks)
        // when surrounded by no-pulse epochs and all nocturnal streams are absent there.
        let mut blind: Vec<bool> = has_beats.iter().map(|&b| !b).collect();
        let mut i = 0;
        while i < epochs {
            if !blind[i] {
                let start = i;
                while i < epochs && !blind[i] {
                    i += 1;
                }
                if start > 0
                    && i < epochs
                    && i - start <= MAX_BRIDGE_EPOCHS
                    && (start..i).all(|e| !has_acm[e] && !has_temp[e] && !has_hrv[e])
                {
                    blind[start..i].fill(true);
                }
            } else {
                i += 1;
            }
        }

        let mut e = 0;
        while e < epochs {
            if !blind[e] {
                e += 1;
                continue;
            }
            let a = e;
            while e < epochs && blind[e] {
                e += 1;
            }
            let b = e;
            let len = b - a;
            if len < MIN_PAUSE_EPOCHS {
                continue;
            }

            let acm_absent = night_has_acm && has_acm[a..b].iter().filter(|&&x| x).count() * 10 < len;
            let temp_absent = night_has_temp && has_temp[a..b].iter().filter(|&&x| x).count() * 10 < len;
            let hrv_absent = night_has_hrv && has_hrv[a..b].iter().filter(|&&x| x).count() * 10 < len;

            let run_start_ds = start_ds + a as i64 * EPOCH_DS;
            let run_end_ds = start_ds + b as i64 * EPOCH_DS;
            let (mut awake_n, mut asleep_n) = (0usize, 0usize);
            for &(ds, state) in &self.sleep_state {
                let mid = ds - EPOCH_DS / 2;
                if (run_start_ds..run_end_ds).contains(&mid) {
                    if state == 0 {
                        awake_n += 1;
                    } else if state == 1 {
                        asleep_n += 1;
                    }
                }
            }
            let ring_awake = awake_n > 0 && awake_n > asleep_n;
            let ring_asleep = asleep_n > 0 && asleep_n >= awake_n;

            let mut motion_count = 0usize;
            let mut motion_active_epochs = 0usize;
            let mut motion_sum = 0.0f64;
            for &(ds, s) in &self.all_day_motion {
                let mid = ds - EPOCH_DS / 2;
                if (run_start_ds..run_end_ds).contains(&mid) {
                    motion_count += 1;
                    motion_sum += s;
                    if s >= 5.0 {
                        motion_active_epochs += 1;
                    }
                }
            }
            let motion_active = motion_count > 0 && (motion_active_epochs >= 2 || motion_sum / motion_count as f64 >= 2.0);

            // Nocturnal-mode pause: at least two active nocturnal streams stopped along
            // with beats (notably skin temp 0x75 + either 0x72 ACM or 0x5d HRV), or 24/7
            // motion shows movement while sleep ACM is absent, or the ring's own
            // sleep_state explicitly marked the stretch awake.
            let nocturnal_streams_paused = (temp_absent && (acm_absent || hrv_absent)) || (acm_absent && hrv_absent);
            let motion_corroborated = motion_active && (acm_absent || !night_has_acm);
            if ring_awake || (!ring_asleep && (nocturnal_streams_paused || motion_corroborated)) {
                wake[a..b].fill(true);
            }
        }
        wake
    }
}

fn cache_key(start_ds: i64, end_ds: i64, captured_unix: i64, night_fp: u64, wake: &[bool]) -> String {
    let mut h = night_fp;
    for &w in wake {
        h = (h ^ u64::from(w)).wrapping_mul(0x0100_0000_01b3);
    }
    format!("{start_ds}:{end_ds}:{captured_unix}:{h:016x}")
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
        let expected_model = cache_model();
        let entries = stored
            .filter(|v| v["model"].as_str() == Some(expected_model.as_str()))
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
            let body = json!({ "model": cache_model(), "nights": self.entries }).to_string();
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
    pub fn stage(
        &mut self,
        streams: &Streams,
        start_ds: i64,
        end_ds: i64,
        captured_unix: i64,
        age: f64,
        bed_gaps: &[(i64, i64)],
    ) -> Option<Value> {
        let night = streams.night(start_ds, end_ds, age);
        let wake = streams.wake_overrides(&night, start_ds, bed_gaps);
        let key = cache_key(start_ds, end_ds, captured_unix, night.fingerprint(), &wake);
        self.used.insert(key.clone());
        if let Some(hit) = self.entries.get(&key) {
            return (!hit.is_null()).then(|| hit.clone());
        }
        let result = oura_sleep::stage(&night).map(|mut s| {
            for (stage, &is_wake) in s.stages.iter_mut().zip(&wake) {
                if is_wake {
                    *stage = 4;
                }
            }
            hypnogram(&s, start_ds, end_ds, captured_unix)
        });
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
                assert!(cache.stage(&streams, start, start + epochs * EPOCH_DS, captured, 40.0, &[]).is_none());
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
    fn cache_invalidates_older_model_tag() {
        let dir = std::env::temp_dir().join(format!("oura-open-staging-rev-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("night.db");
        let cache_path = dir.join("open_sleep_cache.json");
        std::fs::write(
            &cache_path,
            json!({ "model": oura_sleep::MODEL, "nights": { "1000:2500:1:deadbeef": Value::Null } }).to_string(),
        )
        .unwrap();
        assert!(Cache::open(&db).entries.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Populate a synthetic night of `epochs` 30 s epochs with optional skip predicates per stream.
    fn synthetic_streams(
        start_ds: i64,
        epochs: usize,
        skip_beats: impl Fn(usize) -> bool,
        skip_acm: impl Fn(usize) -> bool,
        skip_temp: impl Fn(usize) -> bool,
        skip_hrv: impl Fn(usize) -> bool,
    ) -> Streams {
        let mut s = Streams::default();
        for e in 0..epochs {
            let ep_start = start_ds + e as i64 * EPOCH_DS;
            let ep_end = ep_start + EPOCH_DS;
            if !skip_beats(e) {
                for p in 1..=5 {
                    s.push("ibi_and_amplitude_event", ep_start + p * 60, &json!({ "ibi_ms": vec![1000.0; 6] }));
                }
            }
            if !skip_acm(e) {
                s.push("sleep_acm_period", ep_end, &json!({ "acm_mad": [0.4, 0.8, 0.3, 0.005, 0.01, 0.001] }));
            }
            if !skip_temp(e) {
                s.push("sleep_temp_event", ep_end, &json!({ "temps_c": [36.2] }));
            }
        }
        // Emit 5-min (10-epoch) HRV averages wherever none of the 10 epochs are skipped.
        for block in (0..epochs).step_by(10) {
            let block_end = (block + 10).min(epochs);
            if (block..block_end).all(|e| !skip_hrv(e)) {
                let ds = start_ds + block_end as i64 * EPOCH_DS;
                s.push("hrv_event", ds, &json!({ "interval_min": 5, "rmssd_ms": [55.0], "hr_bpm": [58.0] }));
            }
        }
        s
    }

    #[test]
    fn inter_bedtime_gaps_are_forced_to_wake() {
        let start_ds = 10_000;
        let epochs = 200;
        let gap = (start_ds + 60 * EPOCH_DS, start_ds + 120 * EPOCH_DS);
        let in_gap = |e: usize| (60..120).contains(&e);
        let s = synthetic_streams(start_ds, epochs, in_gap, in_gap, |_| true, |_| true);
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[gap]);
        assert!((60..120).all(|e| wake[e]));
        assert!((0..60).all(|e| !wake[e]) && (120..epochs).all(|e| !wake[e]));
    }

    #[test]
    fn nocturnal_recording_pause_is_marked_wake() {
        let start_ds = 10_000;
        let epochs = 240;
        let in_pause = |e: usize| (80..140).contains(&e);
        let s = synthetic_streams(start_ds, epochs, in_pause, in_pause, in_pause, in_pause);
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[]);
        assert!((80..140).all(|e| wake[e]));
        assert!((0..80).all(|e| !wake[e]) && (140..epochs).all(|e| !wake[e]));
    }

    #[test]
    fn periodic_daytime_pulse_ping_inside_pause_is_bridged() {
        let start_ds = 10_000;
        let epochs = 240;
        let in_pause = |e: usize| (80..140).contains(&e);
        // Simulate a 1-epoch daytime pulse ping at epoch 110 while all nocturnal streams stay paused.
        let s = synthetic_streams(
            start_ds,
            epochs,
            |e| in_pause(e) && e != 110,
            in_pause,
            in_pause,
            in_pause,
        );
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[]);
        assert!((80..140).all(|e| wake[e]), "isolated daytime ping should not split the wake pause");
        assert!((0..80).all(|e| !wake[e]) && (140..epochs).all(|e| !wake[e]));
    }

    #[test]
    fn ppg_only_dropout_while_asleep_is_not_forced_to_wake() {
        let start_ds = 10_000;
        let epochs = 240;
        let in_ppg_drop = |e: usize| (80..110).contains(&e); // 15 min PPG+HRV dropout while asleep
        // Skin temp (0x75) and quiet sleep ACM (0x72) keep running throughout.
        let mut s = synthetic_streams(start_ds, epochs, in_ppg_drop, |_| false, |_| false, in_ppg_drop);
        for e in 80..110 {
            s.push("motion_event", start_ds + (e as i64 + 1) * EPOCH_DS, &json!({ "motion_seconds": 0.0 }));
        }
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[]);
        assert!(wake.iter().all(|&w| !w), "asleep PPG dropout must not be forced to wake");
    }

    #[test]
    fn active_all_day_motion_corroborates_wake_pause_when_sleep_acm_pauses() {
        let start_ds = 10_000;
        let epochs = 200;
        let in_pause = |e: usize| (60..80).contains(&e); // 10 min pause
        // Even without temp/HRV events, active 24/7 motion_event corroborates the pause.
        let mut s = synthetic_streams(start_ds, epochs, in_pause, in_pause, |_| true, |_| true);
        for e in 60..80 {
            s.push("motion_event", start_ds + (e as i64 + 1) * EPOCH_DS, &json!({ "motion_seconds": 12.0 }));
        }
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[]);
        assert!((60..80).all(|e| wake[e]));
        assert!((0..60).all(|e| !wake[e]) && (80..epochs).all(|e| !wake[e]));
    }

    #[test]
    fn ring_sleep_state_awake_and_asleep_guards() {
        let start_ds = 10_000;
        let epochs = 200;
        let gap1 = |e: usize| (40..60).contains(&e);
        let gap2 = |e: usize| (120..140).contains(&e);
        let in_either = |e: usize| gap1(e) || gap2(e);
        let mut s = synthetic_streams(start_ds, epochs, in_either, in_either, in_either, in_either);
        // gap1: ring explicitly says awake (0) -> Wake
        for e in 40..60 {
            s.push("sleep_period_information_2", start_ds + (e as i64 + 1) * EPOCH_DS, &json!({ "sleep_state": 0 }));
        }
        // gap2: ring explicitly says asleep (1) -> guard prevents nocturnal_streams_paused override
        for e in 120..140 {
            s.push("sleep_period_information_2", start_ds + (e as i64 + 1) * EPOCH_DS, &json!({ "sleep_state": 1 }));
        }
        let night = s.night(start_ds, start_ds + epochs as i64 * EPOCH_DS, 35.0);
        let wake = s.wake_overrides(&night, start_ds, &[]);
        assert!((40..60).all(|e| wake[e]));
        assert!((120..140).all(|e| !wake[e]));
    }

    #[test]
    fn agreement_counts_matching_epochs_and_skips_unknown_ones() {
        let ours = json!({ "stages": [2, 2, 1, 4] });
        assert_eq!(agreement(&ours, &json!({ "source": "ring", "stages": [2, 3, 1, 0] }))["agreement_pct"], 67.0);
        assert!(agreement(&ours, &json!({ "stages": [] })).is_null());
    }
}
