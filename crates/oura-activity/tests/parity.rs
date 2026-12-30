//! Pins the Rust features, network and segmentation to the Python code that trained and
//! measured them. `tools/activity_training/export.py` writes the day used here.

use oura_activity::segment::{group, Scores};
use oura_activity::{features, read, Epoch, Motion};
use serde_json::{json, Value};

fn floats(v: &Value) -> Vec<f64> {
    v.as_array().unwrap().iter().map(|x| x.as_f64().unwrap()).collect()
}
fn close(what: &str, got: f64, want: f64, tolerance: f64) {
    assert!((got - want).abs() <= tolerance, "{what}: got {got}, Python says {want}");
}

#[test]
fn rust_reads_the_day_as_python_does() {
    let f: Value = serde_json::from_str(include_str!("parity.json")).unwrap();
    let rest = f["rest"].as_f64().unwrap();
    let day: Vec<Epoch> = (0..f["met"].as_array().unwrap().len())
        .map(|i| Epoch {
            motion: f["motion"][i].is_array().then(|| {
                let m = floats(&f["motion"][i]);
                Motion { gravity: [m[0], m[1], m[2]], seconds: m[3] }
            }),
            met: f["met"][i].as_f64(),
            pulse: f["pulse"][i].as_f64(),
        })
        .collect();

    let x = features::build(&day, rest);
    for (row, want) in f["features"].as_array().unwrap().iter().enumerate() {
        for (c, want) in floats(want).into_iter().enumerate() {
            close(&format!("feature {c} at {}", row * 20), f64::from(x.row(c)[row * 20]), want, 2e-4);
        }
    }

    let r = read(&day, rest);
    for (row, want) in f["probabilities"].as_array().unwrap().iter().enumerate() {
        let p: Vec<f32> = floats(want).into_iter().map(|v| v as f32).collect();
        let (want, got): (Scores, Scores) = (group(&p.try_into().unwrap()), r.scores(row * 5, row * 5 + 1));
        got.iter().zip(want).for_each(|(g, w)| close(&format!("score at {}", row * 5), *g, w, 2e-3));
    }
    for (d, want) in floats(&f["look"]).into_iter().enumerate() {
        close(&format!("look {d}"), f64::from(r.look(220, 290)[d]), want, 1e-2);
    }

    let found: Vec<Value> = r.candidates().iter().filter(|s| s.scores[0] < 0.5).map(|s| json!([s.start, s.end])).collect();
    assert_eq!(Value::from(found), f["segments"]);
}
