//! The Rust inputs and network must match the Python ones they were trained with.
//! The fixture is a synthetic night written by `tools/sleep_training/export.py`.

use oura_sleep::{features, stage, Night};
use serde_json::Value;

fn night() -> (Value, Night) {
    let v: Value = serde_json::from_str(include_str!("fixtures/parity.json")).unwrap();
    let num = |x: &Value| x.as_f64().unwrap();
    let night = Night {
        epochs: v["epochs"].as_u64().unwrap() as usize,
        beats: v["beats"].as_array().unwrap().iter().map(|b| (num(&b[0]), num(&b[1]))).collect(),
        motion: v["motion"].as_array().unwrap().iter().map(|m| m.as_array().map(|m| std::array::from_fn(|i| num(&m[i])))).collect(),
        age: v["age"].as_f64(),
    };
    (v, night)
}

#[test]
fn inputs_match_the_training_code() {
    let (v, n) = night();
    let (pulse, feat) = features::build(&features::clean(&n.beats), &n.motion, n.epochs, n.age);
    for (i, want) in v["pulse"].as_array().unwrap().iter().enumerate() {
        assert!((f64::from(pulse.data[i * 400]) - want.as_f64().unwrap()).abs() < 1e-3, "pulse sample {}", i * 400);
    }
    for (i, row) in v["features"].as_array().unwrap().iter().enumerate() {
        for (k, want) in row.as_array().unwrap().iter().enumerate() {
            let got = f64::from(feat.row(k)[i * 20]);
            assert!((got - want.as_f64().unwrap()).abs() < 2e-3, "epoch {} feature {k}: {got} vs {want}", i * 20);
        }
    }
}

#[test]
fn probabilities_match_the_training_code() {
    let (v, n) = night();
    let s = stage(&n).unwrap();
    assert_eq!(s.stages.len(), n.epochs);
    for (i, row) in v["probabilities"].as_array().unwrap().iter().enumerate() {
        for k in 0..4 {
            let (got, want) = (f64::from(s.probabilities[i * 5][k]), row[k].as_f64().unwrap());
            assert!((got - want).abs() < 5e-3, "epoch {} class {k}: {got} vs {want}", i * 5);
        }
    }
}

#[test]
fn a_night_without_enough_pulse_is_not_staged() {
    let (_, mut n) = night();
    n.beats.truncate(n.beats.len() / 4);
    assert!(stage(&n).is_none());
    assert!(stage(&Night::default()).is_none());
}

#[test]
fn a_night_without_motion_is_still_staged() {
    let (_, mut n) = night();
    n.motion.clear();
    let s = stage(&n).unwrap();
    assert!(s.stages.iter().all(|c| (1..=4).contains(c)));
}
