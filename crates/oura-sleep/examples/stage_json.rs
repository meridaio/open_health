//! Stage nights from JSON lines on stdin, one result per line, to
//! run this exact code on recordings from elsewhere.
//! Each line: `{"epochs":n,"age":40,"beats":[[mid_s,ms],…],"motion":[[6 numbers]|null,…]}`.

use oura_sleep::{stage, Night};
use serde_json::{json, Value};
use std::io::BufRead;

fn main() {
    for line in std::io::stdin().lock().lines() {
        let v: Value = serde_json::from_str(&line.expect("read stdin")).expect("one JSON object per line");
        let list = |k: &str| v[k].as_array().cloned().unwrap_or_default();
        let num = |x: &Value| x.as_f64().unwrap_or(f64::NAN);
        let night = Night {
            epochs: v["epochs"].as_u64().unwrap_or(0) as usize,
            beats: list("beats").iter().map(|b| (num(&b[0]), num(&b[1]))).collect(),
            motion: list("motion").iter().map(|m| m.as_array().map(|m| std::array::from_fn(|i| num(&m[i])))).collect(),
            age: v["age"].as_f64(),
        };
        println!("{}", stage(&night).map_or(Value::Null, |s| json!({ "stages": s.stages, "confidence": s.confidence })));
    }
}
