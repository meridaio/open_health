//! Five graded stats for each morning, and Readiness as their plain average.
//!
//! | stat | what it reads |
//! | --- | --- |
//! | Sleep | the night's own [`crate::sleep_score`] |
//! | Rest | sleep debt carried over the last 14 days |
//! | Recovery | the night's HRV, lowest heart rate and skin temperature against the wearer's own recent nights |
//! | Activity | the last *finished* day: steps, and active energy against the wearer's usual |
//! | Fitness | 28 days of lowest overnight heart rate and active minutes |
//!
//! This is not Oura's Readiness and does not try to reproduce it. Curves are
//! piecewise-linear like the sleep score's. Where published guidance exists, the anchors
//! sit on it:
//!
//! * Steps: Paluch AE, et al. Lancet Public Health 2022;7(3):e219-e228. Benefit levels
//!   off around 8,000-10,000 steps a day under 60, and 6,000-8,000 from 60.
//! * Active minutes: WHO 2020 guidelines, 150-300 moderate minutes a week, with
//!   vigorous minutes counting double.
//!
//! The other anchors (sleep debt, the distance from a personal baseline, overnight heart
//! rate) are our own judgement, not clinical cut-offs.
//!
//! A stat without enough data is `null` and drops out of the average. The ring reports no
//! steps of its own, so steps here are the summary's estimate from movement intensity.

use serde_json::{json, Value};
use std::collections::BTreeMap;

use crate::sleep_score::curve;

/// How many mornings of history the summary carries.
const HISTORY_DAYS: i64 = 30;
/// Readiness needs the night itself plus enough stats for an average to mean something.
const MIN_STATS: usize = 3;
const RECOVERY_WINDOW_DAYS: i64 = 60;
const RECOVERY_MIN_NIGHTS: usize = 5;
const TREND_DAYS: i64 = 28;
const TREND_MIN_DAYS: usize = 7;
const USUAL_MIN_DAYS: usize = 3;
/// A day with less recorded time than this says more about wear than about movement.
const MIN_WORN_MIN: u32 = 10 * 60;

/// Letter for a 0-100 score. Both clients show this letter as it is.
pub fn grade(score: f64) -> &'static str {
    match score.round() {
        s if s >= 95.0 => "S",
        s if s >= 85.0 => "A",
        s if s >= 75.0 => "B",
        _ => "C",
    }
}

/// The main sleep someone woke from on a given day.
#[derive(Clone, Copy, Default)]
pub struct Morning {
    pub in_bed_s: f64,
    pub sleep_score: Option<f64>,
    pub hrv_ms: Option<f64>,
    pub lowest_hr: Option<f64>,
    pub skin_temp: Option<f64>,
}

/// One calendar day of movement.
#[derive(Clone, Copy, Default)]
pub struct Movement {
    pub steps: f64,
    pub active_kcal: f64,
    pub worn_min: u32,
    /// Moderate minutes (3 METs and up), vigorous ones (6 and up) counted twice.
    pub active_min: f64,
}

pub struct Inputs<'a> {
    /// Keyed by wake day, in days since 1970.
    pub mornings: &'a BTreeMap<i64, Morning>,
    pub movement: &'a BTreeMap<i64, Movement>,
    /// Sleep debt in minutes as it stood on a day, `None` without enough history.
    pub debt_min: &'a dyn Fn(i64) -> Option<f64>,
    pub age: f64,
    pub female: bool,
    /// Optional Rest Mode schedule: excludes rest days from baselines and pauses
    /// activity/fitness grade penalties on rest mornings.
    pub rest_schedule: Option<&'a crate::rest_mode::RestSchedule>,
}

struct Stat {
    key: &'static str,
    score: f64,
    note: String,
}

fn is_rest_day(inputs: &Inputs, day: i64) -> bool {
    inputs.rest_schedule.is_some_and(|s| s.is_rest_day(day))
}

fn average(values: &[f64]) -> Option<f64> {
    (!values.is_empty()).then(|| values.iter().sum::<f64>() / values.len() as f64)
}

/// `(mean, sd)`, with the spread held at `floor` or above so that a run of identical
/// nights does not turn a tiny change into an extreme one.
fn baseline(values: &[f64], floor: f64) -> Option<(f64, f64)> {
    if values.len() < RECOVERY_MIN_NIGHTS {
        return None;
    }
    let mean = average(values)?;
    let variance = values.iter().map(|v| (v - mean).powi(2)).sum::<f64>() / values.len() as f64;
    Some((mean, variance.sqrt().max(floor)))
}

fn rest(debt_min: f64) -> Stat {
    let score = curve(
        debt_min,
        &[(0.0, 100.0), (180.0, 85.0), (360.0, 70.0), (540.0, 55.0), (840.0, 30.0), (1200.0, 0.0)],
    );
    let minutes = debt_min.max(0.0).round() as i64;
    let note = match (minutes / 60, minutes % 60) {
        (0, 0) => "No sleep debt over 14 days".into(),
        (0, m) => format!("{m} min of sleep debt over 14 days"),
        (h, 0) => format!("{h} h of sleep debt over 14 days"),
        (h, m) => format!("{h} h {m} min of sleep debt over 14 days"),
    };
    Stat { key: "rest", score, note }
}

/// A night at your own baseline scores 85, the bottom of an A.
fn recovery(inputs: &Inputs, day: i64) -> Option<Stat> {
    let tonight = inputs.mornings.get(&day)?;
    // Exclude Rest Mode nights from the rolling personal baseline so illness or travel
    // does not distort recovery expectations, while still grading tonight honestly.
    let prior = |pick: fn(&Morning) -> Option<f64>| -> Vec<f64> {
        inputs
            .mornings
            .range(day - RECOVERY_WINDOW_DAYS..day)
            .filter(|(&d, _)| !is_rest_day(inputs, d))
            .filter_map(|(_, m)| pick(m))
            .collect()
    };
    let mut parts: Vec<(f64, f64)> = Vec::new(); // (score, weight)
    let mut notes: Vec<String> = Vec::new();

    let hrv = prior(|m| m.hrv_ms);
    let hrv_floor = average(&hrv).unwrap_or(0.0) * 0.05;
    if let (Some(value), Some((mean, sd))) = (tonight.hrv_ms, baseline(&hrv, hrv_floor.max(1.0))) {
        let z = (value - mean) / sd;
        parts.push((curve(z, &[(-3.0, 10.0), (-2.0, 35.0), (-1.0, 65.0), (0.0, 85.0), (1.5, 100.0)]), 0.4));
        notes.push(format!("HRV {value:.0} ms, usually {mean:.0}"));
    }
    if let (Some(value), Some((mean, sd))) = (tonight.lowest_hr, baseline(&prior(|m| m.lowest_hr), 1.5)) {
        let z = (value - mean) / sd;
        parts.push((curve(z, &[(-1.5, 100.0), (0.0, 85.0), (1.0, 65.0), (2.0, 40.0), (3.5, 10.0)]), 0.4));
        notes.push(format!("lowest heart rate {value:.0} bpm, usually {mean:.0}"));
    }
    // Skin temperature alone says too little to stand in for recovery.
    if parts.is_empty() {
        return None;
    }
    if let (Some(value), Some((mean, _))) = (tonight.skin_temp, baseline(&prior(|m| m.skin_temp), 0.1)) {
        // Running warm is the warning sign; running cool counts half as much.
        let drift = value - mean;
        let drift = if drift < 0.0 { -drift / 2.0 } else { drift };
        parts.push((curve(drift, &[(0.0, 100.0), (0.3, 90.0), (0.5, 75.0), (1.0, 40.0), (1.5, 15.0)]), 0.2));
        if drift >= 0.5 {
            notes.push(if value > mean { "skin warmer than usual" } else { "skin cooler than usual" }.into());
        }
    }
    let weight: f64 = parts.iter().map(|p| p.1).sum();
    let mut note = notes.join(", ");
    if let Some(first) = note.get(..1).map(str::to_uppercase) {
        note.replace_range(..1, &first);
    }
    Some(Stat {
        key: "recovery",
        score: parts.iter().map(|p| p.0 * p.1).sum::<f64>() / weight,
        note,
    })
}

/// Scores the day before `day`, so the stat does not start every morning near zero.
fn activity(inputs: &Inputs, day: i64) -> Option<Stat> {
    let worn = |m: &&Movement| m.worn_min >= MIN_WORN_MIN;
    let last = inputs.movement.get(&(day - 1)).filter(worn)?;
    let step_anchors: &[(f64, f64)] = if inputs.age >= 60.0 {
        &[(0.0, 10.0), (2000.0, 45.0), (4000.0, 65.0), (6000.0, 85.0), (8000.0, 95.0), (10_000.0, 100.0)]
    } else {
        &[(0.0, 10.0), (2500.0, 40.0), (5000.0, 65.0), (8000.0, 85.0), (10_000.0, 95.0), (12_500.0, 100.0)]
    };
    let mut parts = vec![curve(last.steps, step_anchors)];
    let mut note = format!("About {:.0} steps yesterday", (last.steps / 100.0).round() * 100.0);
    let usual: Vec<f64> = inputs
        .movement
        .range(day - 1 - TREND_DAYS..day - 1)
        .filter(|(&d, _)| !is_rest_day(inputs, d))
        .map(|(_, m)| m)
        .filter(worn)
        .map(|m| m.active_kcal)
        .collect();
    if usual.len() >= USUAL_MIN_DAYS {
        if let Some(usual) = crate::median_of(&usual).filter(|u| *u > 0.0) {
            let ratio = last.active_kcal / usual;
            parts.push(curve(
                ratio,
                &[(0.0, 20.0), (0.5, 55.0), (0.75, 72.0), (1.0, 85.0), (1.3, 95.0), (1.6, 100.0)],
            ));
            note.push_str(&format!(", {:.0} active kcal, usually {usual:.0}", last.active_kcal));
        }
    }
    Some(Stat { key: "activity", score: average(&parts)?, note })
}

fn fitness(inputs: &Inputs, day: i64) -> Option<Stat> {
    let heart: Vec<f64> = inputs
        .mornings
        .range(day - TREND_DAYS + 1..=day)
        .filter(|(&d, _)| !is_rest_day(inputs, d))
        .filter_map(|(_, m)| m.lowest_hr)
        .collect();
    let minutes: Vec<f64> = inputs
        .movement
        .range(day - TREND_DAYS..day)
        .filter(|(&d, m)| !is_rest_day(inputs, d) && m.worn_min >= MIN_WORN_MIN)
        .map(|(_, m)| m.active_min)
        .collect();
    if heart.len() < TREND_MIN_DAYS || minutes.len() < TREND_MIN_DAYS {
        return None;
    }
    let lowest = crate::median_of(&heart)?;
    let weekly = average(&minutes)? * 7.0;
    // Women's resting heart rate runs about 3 bpm higher at the same fitness.
    let comparable = if inputs.female { lowest - 3.0 } else { lowest };
    let heart_score = curve(
        comparable,
        &[(40.0, 100.0), (48.0, 92.0), (55.0, 80.0), (62.0, 65.0), (70.0, 48.0), (80.0, 28.0), (90.0, 10.0)],
    );
    let minutes_score =
        curve(weekly, &[(0.0, 25.0), (75.0, 55.0), (150.0, 80.0), (300.0, 95.0), (450.0, 100.0)]);
    Some(Stat {
        key: "fitness",
        score: (heart_score + minutes_score) / 2.0,
        note: format!("{lowest:.0} bpm overnight and {weekly:.0} active minutes a week, over 28 days"),
    })
}

/// Every graded morning of the last [`HISTORY_DAYS`], oldest first.
pub fn days(inputs: &Inputs) -> Value {
    let Some((&latest, _)) = inputs.mornings.last_key_value() else {
        return json!([]);
    };
    let mut out = Vec::new();
    for (&day, morning) in inputs.mornings.range(latest - HISTORY_DAYS + 1..=latest) {
        let rest_period = inputs.rest_schedule.and_then(|s| s.active_period_on(day));
        let in_rest = rest_period.is_some();
        let paused_note = rest_period
            .map(|p| format!("Paused during Rest Mode ({})", p.reason_label()));

        let stats: [(&str, Option<Stat>, bool); 5] = [
            (
                "sleep",
                morning.sleep_score.map(|score| Stat {
                    key: "sleep",
                    score,
                    note: "Last night's sleep score".into(),
                }),
                false,
            ),
            ("rest", (inputs.debt_min)(day).map(rest), false),
            ("recovery", recovery(inputs, day), false),
            (
                "activity",
                if in_rest { None } else { activity(inputs, day) },
                in_rest,
            ),
            (
                "fitness",
                if in_rest { None } else { fitness(inputs, day) },
                in_rest,
            ),
        ];
        // Average the rounded scores: it is what someone checking the sum would do.
        let scores: Vec<f64> = stats
            .iter()
            .filter_map(|(_, s, _)| s.as_ref())
            .map(|s| s.score.round())
            .collect();
        let night_known = stats[0].1.is_some() || stats[2].1.is_some();
        // During Rest Mode activity/fitness are excused, so allow 2+ remaining stats
        // (e.g. Sleep + Recovery) to keep Readiness transparent while resting.
        let min_stats = if in_rest { 2 } else { MIN_STATS };
        let total = average(&scores)
            .filter(|_| night_known && scores.len() >= min_stats)
            .map(f64::round);
        let (y, m, d) = crate::civil(day);
        out.push(json!({
            "date": format!("{y:04}-{m:02}-{d:02}"),
            "score": total,
            "grade": total.map(grade),
            "rest_mode": in_rest,
            "rest_reason": rest_period.map(|p| p.reason.as_str()),
            "stats": stats
                .iter()
                .map(|(key, stat, paused)| match stat {
                    Some(s) => json!({
                        "key": s.key, "score": s.score.round(), "grade": grade(s.score),
                        "note": s.note, "paused": false,
                    }),
                    None if *paused => json!({
                        "key": key, "score": null, "grade": null,
                        "note": paused_note.as_deref().unwrap_or("Paused during Rest Mode"),
                        "paused": true,
                    }),
                    None => json!({
                        "key": key, "score": null, "grade": null, "note": null, "paused": false,
                    }),
                })
                .collect::<Vec<_>>(),
        }));
    }
    json!(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn steady() -> (BTreeMap<i64, Morning>, BTreeMap<i64, Movement>) {
        let mornings = (100..=130)
            .map(|d| {
                let wobble = if d % 2 == 0 { 1.0 } else { -1.0 };
                (d, Morning {
                    in_bed_s: 8.0 * 3600.0,
                    sleep_score: Some(88.0),
                    hrv_ms: Some(50.0 + 4.0 * wobble),
                    lowest_hr: Some(52.0 + wobble),
                    skin_temp: Some(35.0),
                })
            })
            .collect();
        let movement = (99..=130)
            .map(|d| (d, Movement { steps: 8000.0, active_kcal: 400.0, worn_min: 1300, active_min: 30.0 }))
            .collect();
        (mornings, movement)
    }

    fn run(mornings: &BTreeMap<i64, Morning>, movement: &BTreeMap<i64, Movement>, debt: Option<f64>) -> Value {
        days(&Inputs {
            mornings,
            movement,
            debt_min: &|_| debt,
            age: 40.0,
            female: false,
            rest_schedule: None,
        })
    }

    fn stat(days: &Value, key: &str) -> Value {
        let last = days.as_array().unwrap().last().unwrap();
        last["stats"].as_array().unwrap().iter().find(|s| s["key"] == key).unwrap().clone()
    }

    #[test]
    fn grades_change_at_the_published_cutoffs() {
        assert_eq!(
            [100.0, 95.0, 94.0, 85.0, 84.0, 75.0, 74.0, 0.0].map(grade),
            ["S", "S", "A", "A", "B", "B", "C", "C"]
        );
        // The letter must match the rounded number printed next to it.
        assert_eq!(grade(84.6), "A");
    }

    #[test]
    fn readiness_is_the_average_of_the_five_stats() {
        let (mornings, movement) = steady();
        let out = run(&mornings, &movement, Some(60.0));
        let last = out.as_array().unwrap().last().unwrap();
        let scores: Vec<f64> =
            last["stats"].as_array().unwrap().iter().map(|s| s["score"].as_f64().unwrap()).collect();
        assert_eq!(scores.len(), 5);
        assert_eq!(last["score"].as_f64().unwrap(), (scores.iter().sum::<f64>() / 5.0).round());
        assert_eq!(out.as_array().unwrap().len(), HISTORY_DAYS as usize);
    }

    #[test]
    fn a_strained_night_lowers_recovery() {
        let (mut mornings, movement) = steady();
        let usual = stat(&run(&mornings, &movement, None), "recovery")["score"].as_f64().unwrap();
        assert!((80.0..=95.0).contains(&usual), "{usual}");
        let night = mornings.get_mut(&130).unwrap();
        (night.hrv_ms, night.lowest_hr, night.skin_temp) = (Some(38.0), Some(58.0), Some(35.8));
        let strained = stat(&run(&mornings, &movement, None), "recovery");
        assert!(strained["score"].as_f64().unwrap() < 40.0, "{strained}");
        assert!(strained["note"].as_str().unwrap().contains("skin warmer"));
    }

    #[test]
    fn activity_reads_the_finished_day_not_the_one_in_progress() {
        let (mornings, mut movement) = steady();
        let before = stat(&run(&mornings, &movement, None), "activity");
        movement.insert(130, Movement { steps: 300.0, active_kcal: 10.0, worn_min: 420, active_min: 0.0 });
        assert_eq!(stat(&run(&mornings, &movement, None), "activity"), before);
        // Mostly unworn yesterday: unknown, rather than a bad grade.
        movement.get_mut(&129).unwrap().worn_min = 200;
        assert!(stat(&run(&mornings, &movement, None), "activity")["score"].is_null());
    }

    #[test]
    fn more_sleep_debt_means_a_lower_rest_score() {
        assert_eq!(rest(0.0).score, 100.0);
        assert_eq!(rest(180.0).score, 85.0);
        assert!(rest(600.0).score < rest(400.0).score);
        assert_eq!(rest(80.0).note, "1 h 20 min of sleep debt over 14 days");
    }

    #[test]
    fn a_new_ring_has_no_readiness_yet() {
        let mornings = BTreeMap::from([(1, Morning { sleep_score: Some(90.0), ..Default::default() })]);
        let out = run(&mornings, &BTreeMap::new(), None);
        assert!(out[0]["score"].is_null() && out[0]["grade"].is_null());
        assert_eq!(stat(&out, "sleep")["grade"], "A");
        assert_eq!(run(&BTreeMap::new(), &BTreeMap::new(), None), json!([]));
    }

    #[test]
    fn rest_mode_pauses_activity_and_fitness_without_hiding_recovery() {
        let (mornings, mut movement) = steady();
        // Almost no steps yesterday (would normally crater Activity).
        movement.insert(129, Movement { steps: 400.0, active_kcal: 20.0, worn_min: 1300, active_min: 0.0 });
        let sched = crate::rest_mode::RestSchedule::from_periods(vec![crate::rest_mode::RestPeriod {
            id: "r1".into(),
            start_day: crate::rest_mode::format_day(130),
            end_day: None,
            reason: "sick".into(),
            note: None,
        }]);
        let out = days(&Inputs {
            mornings: &mornings,
            movement: &movement,
            debt_min: &|_| Some(60.0),
            age: 40.0,
            female: false,
            rest_schedule: Some(&sched),
        });
        let last = out.as_array().unwrap().last().unwrap();
        assert_eq!(last["rest_mode"], true);
        assert_eq!(last["rest_reason"], "sick");
        let act = stat(&out, "activity");
        let fit = stat(&out, "fitness");
        assert_eq!(act["paused"], true);
        assert!(act["score"].is_null());
        assert!(act["note"].as_str().unwrap().contains("Sick"));
        assert_eq!(fit["paused"], true);
        assert!(fit["score"].is_null());
        // Sleep, Rest, and Recovery stay graded transparently and drive the average.
        let rec = stat(&out, "recovery");
        assert_eq!(rec["paused"], false);
        assert!(rec["score"].as_f64().is_some());
        let expected_avg = ((stat(&out, "sleep")["score"].as_f64().unwrap()
            + stat(&out, "rest")["score"].as_f64().unwrap()
            + rec["score"].as_f64().unwrap())
            / 3.0)
            .round();
        assert_eq!(last["score"].as_f64().unwrap(), expected_avg);
    }

    #[test]
    fn rest_mode_excludes_sick_days_from_recovery_baseline() {
        let (mut mornings, movement) = steady();
        // Days 120..=125 had severe fever / low HRV, marked as Rest Mode.
        for d in 120..=125 {
            let m = mornings.get_mut(&d).unwrap();
            m.hrv_ms = Some(20.0);
            m.lowest_hr = Some(72.0);
            m.skin_temp = Some(37.2);
        }
        let sched = crate::rest_mode::RestSchedule::from_periods(vec![crate::rest_mode::RestPeriod {
            id: "sick1".into(),
            start_day: crate::rest_mode::format_day(120),
            end_day: Some(crate::rest_mode::format_day(125)),
            reason: "sick".into(),
            note: None,
        }]);
        let protected = days(&Inputs {
            mornings: &mornings,
            movement: &movement,
            debt_min: &|_| None,
            age: 40.0,
            female: false,
            rest_schedule: Some(&sched),
        });
        let unprotected = run(&mornings, &movement, None);
        let p_note = stat(&protected, "recovery")["note"].as_str().unwrap().to_string();
        let u_note = stat(&unprotected, "recovery")["note"].as_str().unwrap().to_string();
        // Protected baseline stays anchored around 50 ms HRV and 52 bpm RHR instead of being dragged down/up.
        assert!(p_note.contains("usually 50"), "protected note: {p_note}");
        assert!(p_note.contains("usually 52"), "protected note: {p_note}");
        assert!(!u_note.contains("usually 50"), "unprotected note should drift: {u_note}");
    }
}
