//! Sleep-score nights from JSON lines on stdin, one score per line. Used by
//! `tools/sleep_training/nightly.py` to compare the score from predicted stages with
//! the score from lab stages. Each line: `[asleep_min, efficiency_pct,
//! onset_latency_min, waso_min, long_awakenings, deep_pct, rem_pct, age]`.

use oura_summary::sleep_score::{score_night, NightInput};
use std::io::BufRead;

fn main() {
    for line in std::io::stdin().lock().lines() {
        let v: Vec<f64> = serde_json::from_str(&line.expect("read stdin")).expect("a JSON array per line");
        let night = score_night(NightInput {
            asleep_min: Some(v[0]),
            efficiency_pct: Some(v[1]),
            onset_latency_min: Some(v[2]),
            waso_min: Some(v[3]),
            long_awakenings: Some(v[4]),
            deep_pct: Some(v[5]),
            rem_pct: Some(v[6]),
            age: v[7],
            ..Default::default()
        });
        println!("{}", night["score"]);
    }
}
