//! Finds activities with our own detector ([`oura_activity`]) and lets the wearer's labels
//! have the last word.
//!
//! Both clients get the result through `build_summary` as `activity[]`.
//!
//! | input | ring event | use |
//! |---|---|---|
//! | movement | `motion_event` (0x47) | one 30 s window ending at the event time |
//! | effort | `activity_information` (0x50) | one MET value per minute from the event time on |
//! | pulse | `green_ibi_quality_event` (0x80), `ibi_and_amplitude_event` (0x60) | mean of a packet, at its time |

use crate::activity_labels::{Label, NOT_ACTIVITY};
use oura_activity::personal::{self, Lesson, Look, NAMES};
use oura_activity::segment::{Scores, Segment};
use oura_activity::{Epoch, Motion, EPOCH_S};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};

/// `source` of these sessions.
pub const SOURCE: &str = "open_activity";
const DAY_S: i64 = 86_400;
/// Read before and after each day, so an activity around midnight is seen whole.
const MARGIN_S: i64 = 2 * 3600;
/// Share of a labelled span the ring must have covered for it to teach anything.
const MIN_COVERAGE: f64 = 0.5;
/// Offered to a wearer who has named nothing yet.
const COMMON: [&str; 16] = [
    "walking", "running", "cycling", "strength training", "swimming", "hiking", "yoga", "pilates", "tennis", "padel", "football", "basketball", "climbing", "rowing", "elliptical",
    "housework",
];
/// Nights behind the resting pulse.
const NIGHTS: usize = 14;

/// The ring's daytime streams on a shared 30 s clock, by epoch number since 1970.
#[derive(Default)]
pub struct Streams {
    epochs: BTreeMap<i64, Epoch>,
}

impl Streams {
    fn at(&mut self, unix: f64) -> &mut Epoch {
        self.epochs.entry((unix / EPOCH_S as f64).floor() as i64).or_default()
    }

    /// Whether [`push`](Self::push) does anything with this event.
    pub fn reads(name: &str) -> bool {
        matches!(name, "motion_event" | "activity_information" | "green_ibi_quality_event" | "ibi_and_amplitude_event")
    }

    /// Take the event if it is one the detector reads. `unix` is the event's own time.
    pub fn push(&mut self, name: &str, unix: f64, v: &Value) {
        let numbers = |key: &str| -> Vec<f64> { v[key].as_array().map_or(Vec::new(), |a| a.iter().filter_map(Value::as_f64).collect()) };
        let mut pulse = |bpm: Vec<f64>| {
            let ok: Vec<f64> = bpm.into_iter().filter(|b| (30.0..=230.0).contains(b)).collect();
            if !ok.is_empty() {
                self.at(unix).pulse = Some(ok.iter().sum::<f64>() / ok.len() as f64);
            }
        };
        match name {
            "motion_event" => {
                let axis = |k: &str| v[k].as_f64().map(|mg| mg / 1000.0);
                if let (Some(x), Some(y), Some(z), Some(s)) = (axis("avg_x"), axis("avg_y"), axis("avg_z"), v["motion_seconds"].as_f64()) {
                    // the window ends at the event time: its middle is 15 s earlier
                    self.at(unix - 15.0).motion = Some(Motion { gravity: [x, y, z], seconds: s.min(30.0) });
                }
            }
            "activity_information" => {
                for (i, met) in numbers("met").into_iter().enumerate() {
                    for half in 0..2 {
                        self.at(unix + i as f64 * 60.0 + half as f64 * 30.0).met = Some(met);
                    }
                }
            }
            "green_ibi_quality_event" => pulse(numbers("hr_bpm")),
            "ibi_and_amplitude_event" => pulse(numbers("ibi_ms").into_iter().filter(|ms| *ms > 0.0).map(|ms| 60_000.0 / ms).collect()),
            _ => {}
        }
    }

    fn stretch(&self, start: i64, end: i64) -> Vec<Epoch> {
        let mut out = vec![Epoch::default(); (end - start).max(0) as usize];
        for (&i, e) in self.epochs.range(start..end.max(start)) {
            out[(i - start) as usize] = *e;
        }
        // Packets drift against the 30 s clock, so now and then two share an epoch and the
        // next one is empty. That is not missing data.
        for i in 1..out.len().saturating_sub(1) {
            let (before, after) = (out[i - 1], out[i + 1]);
            out[i].motion = out[i].motion.or(before.motion.filter(|_| after.motion.is_some()));
            out[i].met = out[i].met.or(before.met.filter(|_| after.met.is_some()));
        }
        out
    }
}

fn worn(e: &Epoch) -> bool {
    e.motion.is_some() || e.met.is_some()
}

/// A stretch the network has judged, on the shared 30 s clock.
#[derive(Clone, Debug)]
struct Judged {
    start: i64,
    end: i64,
    scores: Scores,
    look: Look,
}

impl Judged {
    fn json(&self) -> Value {
        json!([self.start, self.end, self.scores, self.look])
    }
    fn parse(v: &Value) -> Option<Self> {
        let floats = |v: &Value| -> Option<Vec<f64>> { v.as_array()?.iter().map(Value::as_f64).collect() };
        let look: Vec<f32> = floats(&v[3])?.into_iter().map(|x| x as f32).collect();
        Some(Judged { start: v[0].as_i64()?, end: v[1].as_i64()?, scores: floats(&v[2])?.try_into().ok()?, look: look.try_into().ok()? })
    }
}

/// FNV-1a over the inputs, to recognise a stretch that was already read.
fn fingerprint(day: &[Epoch], rest: f64) -> u64 {
    let mut h = 0xcbf2_9ce4_8422_2325u64;
    let mut add = |x: f64| x.to_bits().to_le_bytes().iter().for_each(|b| h = (h ^ u64::from(*b)).wrapping_mul(0x0100_0000_01b3));
    add(rest);
    for e in day {
        let [x, y, z, s] = e.motion.map_or([-9.0; 4], |m| [m.gravity[0], m.gravity[1], m.gravity[2], m.seconds]);
        [x, y, z, s, e.met.unwrap_or(-1.0), e.pulse.unwrap_or(-1.0)].into_iter().for_each(&mut add);
    }
    h
}

/// Days already read, kept next to the database so opening the app does not re-run the
/// network over the whole history.
struct Cache {
    path: PathBuf,
    entries: HashMap<String, Value>,
    used: HashSet<String>,
    dirty: bool,
}

impl Cache {
    fn open(db: &Path) -> Self {
        let path = db.with_file_name("open_activity_cache.json");
        let stored: Option<Value> = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice(&b).ok());
        let entries = stored
            .filter(|v| v["model"] == oura_activity::MODEL)
            .and_then(|v| v["stretches"].as_object().cloned())
            .map(|m| m.into_iter().collect())
            .unwrap_or_default();
        Cache { path, entries, used: HashSet::new(), dirty: false }
    }

    fn get(&mut self, key: &str) -> Option<Vec<Judged>> {
        let hit = self.entries.get(key)?.as_array()?.iter().map(Judged::parse).collect::<Option<Vec<_>>>()?;
        self.used.insert(key.to_string());
        Some(hit)
    }

    fn put(&mut self, key: String, found: &[Judged]) {
        self.entries.insert(key.clone(), found.iter().map(Judged::json).collect());
        self.used.insert(key);
        self.dirty = true;
    }

    /// Best effort: a read-only folder only costs the time to read the days again.
    fn save(mut self) {
        let stored = self.entries.len();
        let used = &self.used;
        self.entries.retain(|k, _| used.contains(k));
        if self.dirty || self.entries.len() != stored {
            let body = json!({ "model": oura_activity::MODEL, "stretches": self.entries }).to_string();
            let tmp = self.path.with_extension(format!("json.{}.tmp", std::process::id()));
            if std::fs::write(&tmp, body).and_then(|()| std::fs::rename(&tmp, &self.path)).is_err() {
                let _ = std::fs::remove_file(&tmp);
            }
        }
    }
}

/// What to read: a day in search of activities, or one span the wearer has labelled.
struct Job {
    key: String,
    start: i64,
    day: Vec<Epoch>,
    rest: f64,
    /// Judge exactly this span instead of searching.
    span: Option<(i64, i64)>,
}

fn run(job: &Job) -> Vec<Judged> {
    let r = oura_activity::read(&job.day, job.rest);
    let judge = |a: usize, b: usize, scores: Scores| Judged { start: job.start + a as i64, end: job.start + b as i64, scores, look: r.look(a, b) };
    match job.span {
        Some((a, b)) => {
            let (a, b) = ((a - job.start) as usize, (b - job.start) as usize);
            vec![judge(a, b, r.scores(a, b))]
        }
        None => r.candidates().into_iter().map(|Segment { start, end, scores }| judge(start, end, scores)).collect(),
    }
}

/// Read the stretches the cache does not have, on a few threads: the first look at a long
/// history is the slow one.
fn read_all(jobs: Vec<Job>, cache: &mut Cache) -> HashMap<String, Vec<Judged>> {
    let (mut done, mut todo) = (HashMap::new(), Vec::new());
    for job in jobs {
        match cache.get(&job.key) {
            Some(hit) => {
                done.insert(job.key, hit);
            }
            None => todo.push(job),
        }
    }
    let threads = std::thread::available_parallelism().map_or(1, |n| n.get()).min(4).min(todo.len().max(1));
    let fresh: Vec<(String, Vec<Judged>)> = std::thread::scope(|s| {
        let share = todo.len().div_ceil(threads).max(1);
        let workers: Vec<_> = todo.chunks(share).map(|c| s.spawn(move || c.iter().map(|j| (j.key.clone(), run(j))).collect::<Vec<_>>())).collect();
        workers.into_iter().flat_map(|w| w.join().unwrap_or_default()).collect()
    });
    for (key, found) in fresh {
        cache.put(key.clone(), &found);
        done.insert(key, found);
    }
    done
}

fn overlap(a: (i64, i64), b: (i64, i64)) -> i64 {
    (a.1.min(b.1) - a.0.max(b.0)).max(0)
}

/// A night's sleep: its span in unix seconds and the lowest pulse in it.
#[derive(Clone, Copy, Debug)]
pub struct Night {
    pub start: f64,
    pub end: f64,
    pub lowest_pulse: Option<f64>,
}

/// Resting pulse as known at `unix`: the median of the last two weeks of nights, or of the
/// first two weeks for days before that. In steps of 5, because a different value means
/// reading the day again.
fn resting(nights: &[Night], unix: i64) -> f64 {
    let known: Vec<(f64, f64)> = nights.iter().filter_map(|n| Some((n.end, n.lowest_pulse?))).collect();
    let before = known.iter().filter(|n| n.0 <= unix as f64).count().max(NIGHTS.min(known.len()));
    let mut pulse: Vec<f64> = known[before.saturating_sub(NIGHTS)..before].iter().map(|n| n.1).collect();
    pulse.sort_by(f64::total_cmp);
    pulse.get(pulse.len() / 2).map_or(60.0, |p| ((p / 5.0).round() * 5.0).clamp(40.0, 80.0))
}

/// Every activity, oldest first. Nothing is detected inside `nights` (oldest first), though
/// the wearer may still label it.
pub fn sessions(db: &Path, streams: &Streams, labels: &[Label], nights: &[Night], tz: f64) -> Vec<Value> {
    let (Some(&first), Some(&last)) = (streams.epochs.keys().next(), streams.epochs.keys().next_back()) else {
        return labels.iter().filter(|l| l.is_activity()).map(|l| told(l, None, tz)).collect();
    };
    let offset = (tz * 3600.0).round() as i64;
    let epoch = |unix: i64| unix.div_euclid(EPOCH_S);
    let midnight = |day: i64| epoch(day * DAY_S - offset);
    let day_of = |e: i64| (e * EPOCH_S + offset).div_euclid(DAY_S);
    let margin = MARGIN_S / EPOCH_S;

    let mut jobs = Vec::new();
    let days: Vec<i64> = (day_of(first)..=day_of(last)).filter(|&d| streams.epochs.range(midnight(d)..midnight(d + 1)).any(|(_, e)| worn(e))).collect();
    for &d in &days {
        let start = (midnight(d) - margin).max(first);
        let day = streams.stretch(start, (midnight(d + 1) + margin).min(last + 1));
        let rest = resting(nights, (d + 1) * DAY_S - offset);
        jobs.push(Job { key: format!("{start}:{:016x}", fingerprint(&day, rest)), start, day, rest, span: None });
    }
    let mut lesson_keys = Vec::new();
    for l in labels {
        let (a, b) = (epoch(l.start), epoch(l.end - 1) + 1);
        let covered = streams.epochs.range(a..b).filter(|(_, e)| worn(e)).count();
        let useful = covered as f64 >= MIN_COVERAGE * (b - a) as f64;
        lesson_keys.push(useful.then(|| {
            let start = a - margin;
            let day = streams.stretch(start, b + margin);
            let rest = resting(nights, l.end);
            let key = format!("{a}-{b}:{:016x}", fingerprint(&day, rest));
            jobs.push(Job { key: key.clone(), start, day, rest, span: Some((a, b)) });
            key
        }));
    }
    let day_keys: Vec<(i64, String)> = days.iter().copied().zip(jobs.iter().map(|j| j.key.clone())).collect();
    let mut cache = Cache::open(db);
    let read = read_all(jobs, &mut cache);
    cache.save();

    let taught: Vec<Option<&Judged>> = lesson_keys.iter().map(|k| read.get(k.as_ref()?)?.first()).collect();
    let lessons: Vec<Lesson> = labels.iter().zip(&taught).filter_map(|(l, j)| Some(Lesson { name: l.name.clone(), look: j.as_ref()?.look })).collect();

    let mut shown: Vec<(i64, i64)> = Vec::new();
    let mut out: Vec<Value> = labels.iter().zip(&taught).filter(|(l, _)| l.is_activity()).map(|(l, j)| told(l, *j, tz)).collect();
    for (d, key) in day_keys {
        for j in read.get(&key).into_iter().flatten() {
            let span = (j.start * EPOCH_S, j.end * EPOCH_S);
            let half = (span.1 - span.0) / 2;
            let asleep: i64 = nights.iter().map(|n| overlap(span, (n.start as i64, n.end as i64))).sum();
            // an activity around midnight is found from both days; it belongs to its middle
            let elsewhere = day_of((j.start + j.end) / 2) != d || shown.iter().any(|&s| overlap(span, s) > half);
            let answered = labels.iter().any(|l| 2 * l.overlap(span.0, span.1) > (span.1 - span.0).min(l.end - l.start));
            if elsewhere || asleep > half || answered {
                continue;
            }
            if let Some(s) = found(j, &lessons, tz) {
                shown.push(span);
                out.push(s);
            }
        }
    }
    out.sort_by_key(|s| s["start_unix"].as_i64());
    for s in &mut out {
        measure(s, streams);
    }
    out
}

/// A detected activity, or `None` when it more likely was nothing.
fn found(j: &Judged, lessons: &[Lesson], tz: f64) -> Option<Value> {
    let names = personal::names(&j.scores, &j.look, lessons);
    let nothing = names.iter().find(|n| n.0 == NAMES[0]).map_or(0.0, |n| n.1);
    let guesses: Vec<&(String, f64)> = names.iter().filter(|n| n.0 != NAMES[0]).take(3).collect();
    if nothing >= 0.5 {
        return None;
    }
    let mut s = frame(j.start * EPOCH_S, j.end * EPOCH_S, &guesses.first()?.0, tz);
    s["status"] = json!("detected");
    s["label_confidence"] = json!(round(guesses[0].1, 3));
    s["top3"] = guesses.iter().map(|g| json!([g.0, round(g.1, 3)])).collect();
    // whether the wearer's corrections changed the answer
    s["learned"] = json!(personal::names(&j.scores, &j.look, &[]).iter().find(|n| n.0 != NAMES[0]).map(|n| &n.0) != Some(&guesses[0].0));
    Some(s)
}

/// An activity the wearer named.
fn told(l: &Label, j: Option<&Judged>, tz: f64) -> Value {
    let mut s = frame(l.start, l.end, &l.name, tz);
    s["status"] = json!("confirmed");
    s["label_confidence"] = json!(1.0);
    s["top3"] = json!([]);
    s["learned"] = json!(false);
    if let Some(j) = j {
        let guess = personal::names(&j.scores, &j.look, &[]).into_iter().next();
        s["model_label"] = json!(guess.map(|g| g.0).filter(|g| g != NOT_ACTIVITY));
    }
    s
}

fn frame(start: i64, end: i64, name: &str, tz: f64) -> Value {
    let clock = |unix: i64| -> (String, String) {
        let local = unix + (tz * 3600.0).round() as i64;
        let ((y, m, d), s) = (crate::civil(local.div_euclid(DAY_S)), local.rem_euclid(DAY_S));
        (format!("{y:04}-{m:02}-{d:02}"), format!("{:02}:{:02}", s / 3600, s % 3600 / 60))
    };
    let ((day, from), (_, to)) = (clock(start), clock(end));
    json!({
        "source": SOURCE,
        "start_unix": start,
        "end_unix": end,
        "start": format!("{day} {from}"),
        "end": to,
        "duration_min": ((end - start) as f64 / 60.0).round() as i64,
        "label": name,
        // a walk is an activity but not a workout
        "is_workout": if name == "walking" { 0.0 } else { 1.0 },
    })
}

/// Detections the wearer rejected, so that a slip can be undone.
pub fn dismissed(labels: &[Label], tz: f64) -> Vec<Value> {
    labels.iter().filter(|l| !l.is_activity()).map(|l| frame(l.start, l.end, NOT_ACTIVITY, tz)).collect()
}

/// Names to offer: the wearer's own, most used first, then common ones.
pub fn names(labels: &[Label]) -> Vec<String> {
    let mut used: BTreeMap<&str, usize> = BTreeMap::new();
    labels.iter().filter(|l| l.is_activity()).for_each(|l| *used.entry(&l.name).or_default() += 1);
    let mut out: Vec<(&str, usize)> = used.into_iter().collect();
    out.sort_by_key(|(_, n)| std::cmp::Reverse(*n));
    let mut out: Vec<String> = out.into_iter().map(|(n, _)| n.to_string()).collect();
    for name in COMMON {
        if !out.iter().any(|n| n == name) {
            out.push(name.to_string());
        }
    }
    out
}

/// Note what Oura's activity model (`{sessions: [{start, duration_min, label}]}`, dashboard
/// only) called the same time, as `reference`.
pub fn compare(ours: &mut [Value], oura: Option<&Value>) {
    let minute = |start: &str| -> Option<i64> {
        let (date, time) = start.split_once(' ')?;
        let mut d = date.split('-').map(|x| x.parse::<i64>().ok());
        let mut t = time.split(':').map(|x| x.parse::<i64>().ok());
        let day = crate::days_from_civil(d.next()??, d.next()?? as u32, d.next()?? as u32);
        Some(day * 1440 + t.next()?? * 60 + t.next()??)
    };
    let span = |s: &Value| -> Option<(i64, i64)> {
        let start = minute(s["start"].as_str()?)?;
        Some((start, start + s["duration_min"].as_f64()? as i64))
    };
    let theirs: Vec<((i64, i64), &Value)> = oura.and_then(|v| v["sessions"].as_array()).into_iter().flatten().filter_map(|s| Some((span(s)?, &s["label"]))).collect();
    for s in ours {
        let Some(me) = span(s) else { continue };
        let same = theirs.iter().filter(|t| 2 * overlap(me, t.0) >= me.1 - me.0).max_by_key(|t| overlap(me, t.0));
        if let Some((_, label)) = same {
            s["reference"] = (*label).clone();
        }
    }
}

/// Pulse and effort over the session, from the ring.
fn measure(s: &mut Value, streams: &Streams) {
    let (Some(a), Some(b)) = (s["start_unix"].as_i64(), s["end_unix"].as_i64()) else { return };
    let span: Vec<&Epoch> = streams.epochs.range(a.div_euclid(EPOCH_S)..(b - 1).div_euclid(EPOCH_S) + 1).map(|(_, e)| e).collect();
    let mean = |v: &[f64]| if v.is_empty() { None } else { Some(v.iter().sum::<f64>() / v.len() as f64) };
    let pulse: Vec<f64> = span.iter().filter_map(|e| e.pulse).collect();
    let met: Vec<f64> = span.iter().filter_map(|e| e.met).collect();
    s["avg_hr"] = json!(mean(&pulse).map(f64::round));
    s["max_hr"] = json!(pulse.iter().copied().reduce(f64::max).map(f64::round));
    s["avg_met"] = json!(mean(&met).map(|m| round(m, 1)));
}

fn round(x: f64, digits: i32) -> f64 {
    let k = 10f64.powi(digits);
    (x * k).round() / k
}

#[cfg(test)]
mod tests {
    use super::*;

    const MIDNIGHT: i64 = 1_785_024_000;

    /// `days` quiet days, each with a hard 40-minute run at 17:00 UTC.
    fn runs(days: i64) -> Streams {
        let mut s = Streams::default();
        for i in 0..days * DAY_S / EPOCH_S {
            let t = i * EPOCH_S;
            let running = (17 * 3600..17 * 3600 + 2400).contains(&(t % DAY_S));
            let unix = (MIDNIGHT + t) as f64;
            let wobble = (i % 7) as f64;
            let (x, secs, met, bpm) = if running { (-820.0 + 8.0 * wobble, 30, 10.2, 158.0) } else { (180.0 + 40.0 * (i / 90 % 5) as f64, i % 4, 1.2, 64.0) };
            s.push("motion_event", unix + 30.0, &json!({ "avg_x": x, "avg_y": 210.0 - 16.0 * wobble, "avg_z": -430.0, "motion_seconds": secs }));
            if i % 2 == 0 {
                s.push("activity_information", unix, &json!({ "met": [met] }));
            }
            if i % 5 == 0 {
                s.push("green_ibi_quality_event", unix, &json!({ "hr_bpm": [bpm + wobble, bpm, 0] }));
            }
        }
        s
    }
    fn db(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("oura-activity-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("oura.db")
    }
    fn label(s: &Value, name: &str) -> Label {
        Label { start: s["start_unix"].as_i64().unwrap(), end: s["end_unix"].as_i64().unwrap(), name: name.into() }
    }

    #[test]
    fn a_run_is_found_once_with_its_time_and_pulse_and_read_from_the_cache_afterwards() {
        let (db, streams) = (db("run"), runs(1));
        let found = sessions(&db, &streams, &[], &[], 2.0);
        assert_eq!(found.len(), 1, "{found:?}");
        let s = &found[0];
        assert_eq!((s["label"].as_str(), s["status"].as_str(), s["source"].as_str()), (Some("running"), Some("detected"), Some(SOURCE)));
        assert!((s["start_unix"].as_i64().unwrap() - (MIDNIGHT + 17 * 3600)).abs() <= 180, "{s}");
        assert!((s["duration_min"].as_i64().unwrap() - 40).abs() <= 4, "{s}");
        assert!(s["start"].as_str().unwrap().contains(" 1"), "{s}");
        assert!((150.0..165.0).contains(&s["avg_hr"].as_f64().unwrap()), "{s}");
        let stored = std::fs::read(db.with_file_name("open_activity_cache.json")).unwrap();
        assert_eq!(sessions(&db, &streams, &[], &[], 2.0), found);
        assert_eq!(std::fs::read(db.with_file_name("open_activity_cache.json")).unwrap(), stored);
    }

    #[test]
    fn a_new_name_is_kept_as_given_and_carries_over_to_the_next_lookalike() {
        let (db, streams) = (db("rename"), runs(2));
        let found = sessions(&db, &streams, &[], &[], 0.0);
        assert_eq!(found.len(), 2, "{found:?}");
        let after = sessions(&db, &streams, &[label(&found[0], "parkour")], &[], 0.0);
        let got: Vec<_> = after.iter().map(|s| (s["label"].as_str().unwrap(), s["status"].as_str().unwrap(), s["learned"].as_bool().unwrap())).collect();
        assert_eq!(got, [("parkour", "confirmed", false), ("parkour", "detected", true)]);
        assert_eq!(after[0]["model_label"], "running");
    }

    #[test]
    fn a_rejected_detection_disappears_and_so_does_the_next_lookalike() {
        let (db, streams) = (db("reject"), runs(2));
        let found = sessions(&db, &streams, &[], &[], 0.0);
        assert!(sessions(&db, &streams, &[label(&found[0], NOT_ACTIVITY)], &[], 0.0).is_empty());
    }

    #[test]
    fn sleep_hides_detections_but_never_what_the_wearer_added() {
        let (db, streams) = (db("sleep"), runs(1));
        let noon = (MIDNIGHT + 12 * 3600) as f64;
        let nap = Night { start: noon, end: noon + 8.0 * 3600.0, lowest_pulse: Some(52.0) };
        assert!(sessions(&db, &streams, &[], &[nap], 0.0).is_empty());
        let mine = Label { start: MIDNIGHT + 18 * 3600, end: MIDNIGHT + 19 * 3600, name: "yoga".into() };
        let far = Label { start: MIDNIGHT + 90 * DAY_S, end: MIDNIGHT + 90 * DAY_S + 1800, name: "swimming".into() };
        let got = sessions(&db, &streams, &[mine.clone(), far.clone()], &[nap], 0.0);
        assert_eq!(got.iter().map(|s| s["label"].as_str().unwrap()).collect::<Vec<_>>(), ["yoga", "swimming"]);
        assert_eq!(sessions(&db, &Streams::default(), &[mine, far], &[], 0.0).len(), 2);
    }

    #[test]
    fn a_packet_that_drifted_into_its_neighbour_leaves_no_hole_but_a_real_gap_stays() {
        let mut s = Streams::default();
        for unix in [30.0, 60.0, 89.0, 121.0, 300.0] {
            s.push("motion_event", unix + 14.0, &json!({ "avg_x": 0, "avg_y": 0, "avg_z": 1000, "motion_seconds": 9 }));
        }
        let seen: Vec<bool> = s.stretch(0, 11).iter().map(|e| e.motion.is_some()).collect();
        assert_eq!(seen, [true, true, true, true, true, false, false, false, false, true, false]);
    }

    #[test]
    fn the_wearers_most_used_names_are_offered_first_and_rejections_are_listed_apart() {
        let l = |start: i64, name: &str| Label { start, end: start + 1800, name: name.into() };
        let labels = [l(0, "yoga"), l(5000, "bouldering"), l(9000, "bouldering"), l(20_000, NOT_ACTIVITY)];
        assert_eq!(names(&labels)[..3], ["bouldering", "yoga", "walking"]);
        assert_eq!(names(&labels).iter().filter(|n| *n == "yoga").count(), 1);
        assert_eq!(dismissed(&labels, 0.0).iter().map(|d| d["start_unix"].as_i64().unwrap()).collect::<Vec<_>>(), [20_000]);
    }

    #[test]
    fn oura_names_are_only_a_comparison() {
        let mut ours = vec![json!({ "start": "2026-07-25 23:50", "duration_min": 40, "label": "running" })];
        compare(&mut ours, Some(&json!({ "sessions": [{ "start": "2026-07-26 00:00", "duration_min": 25, "label": "soccer" }, { "start": "bad" }] })));
        assert_eq!((ours[0]["label"].as_str(), ours[0]["reference"].as_str()), (Some("running"), Some("soccer")));
    }

    #[test]
    fn the_resting_pulse_of_a_past_day_does_not_move_when_new_nights_arrive() {
        let night = |d: i64, bpm: f64| Night { start: (d * DAY_S) as f64, end: (d * DAY_S + 28_800) as f64, lowest_pulse: Some(bpm) };
        let mut nights: Vec<Night> = (0..20).map(|d| night(d, 48.0)).collect();
        let before = resting(&nights, 21 * DAY_S);
        nights.extend((21..60).map(|d| night(d, 66.0)));
        assert_eq!((before, resting(&nights, 21 * DAY_S), resting(&nights, 60 * DAY_S)), (50.0, 50.0, 65.0));
        assert_eq!(resting(&[], 0), 60.0);
    }
}
