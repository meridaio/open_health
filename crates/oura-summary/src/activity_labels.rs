//! What the wearer says an activity was.
//!
//! Kept in `activity_labels.json` next to the database, so both clients write one format.
//! A label is a time span with a name: `running`, `padel`, anything the wearer types, or
//! [`NOT_ACTIVITY`] for a detection that was wrong. Labels are shown exactly as given and are
//! the examples the detector learns this wearer's habits from.

use anyhow::{ensure, Context, Result};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// The name of a span the wearer says was no activity at all.
pub const NOT_ACTIVITY: &str = "none";
const MIN_S: i64 = 60;
const MAX_S: i64 = 24 * 3600;
const MAX_NAME: usize = 40;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Label {
    pub start: i64,
    pub end: i64,
    pub name: String,
}

impl Label {
    pub fn is_activity(&self) -> bool {
        self.name != NOT_ACTIVITY
    }

    /// Seconds shared with `[start, end)`.
    pub fn overlap(&self, start: i64, end: i64) -> i64 {
        (self.end.min(end) - self.start.max(start)).max(0)
    }

    /// Whether the two spans are the same activity rather than neighbours that touch.
    fn same_as(&self, start: i64, end: i64) -> bool {
        2 * self.overlap(start, end) > (self.end - self.start).min(end - start)
    }
}

pub fn path(db: &Path) -> PathBuf {
    db.parent().unwrap_or(Path::new(".")).join("activity_labels.json")
}

/// One spelling per activity, so "Run" and "running" teach the same thing.
pub fn canonical(name: &str) -> String {
    let name = name.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
    let known = match name.as_str() {
        "walk" => "walking",
        "run" | "jog" | "jogging" | "indoor run" | "treadmill" => "running",
        "bike" | "biking" | "cycle" | "ride" | "bicycling" => "cycling",
        "swim" => "swimming",
        "hike" => "hiking",
        "weights" | "strength" | "gym" | "weight training" | "strengthtraining" | "strength training" => "strength training",
        "not an activity" | "nothing" => NOT_ACTIVITY,
        _ => return name.chars().take(MAX_NAME).collect(),
    };
    known.to_string()
}

/// Every stored label, oldest first. A missing file is an empty list; a damaged one is an
/// error, so that a save never replaces labels it could not read.
fn load(db: &Path) -> Result<Vec<Label>> {
    let text = match std::fs::read_to_string(path(db)) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(e) => return Err(e).context("reading activity_labels.json"),
    };
    let v: Value = serde_json::from_str(&text).context("activity_labels.json is not valid JSON")?;
    let list = v["labels"].as_array().context("activity_labels.json has no labels list")?;
    let mut out: Vec<Label> = list
        .iter()
        .filter_map(|l| {
            let (start, end) = (l["start_unix"].as_i64()?, l["end_unix"].as_i64()?);
            let name = canonical(l["label"].as_str()?);
            (!name.is_empty() && (MIN_S..=MAX_S).contains(&end.checked_sub(start)?)).then_some(Label { start, end, name })
        })
        .collect();
    out.sort_by_key(|l| (l.start, l.end));
    Ok(out)
}

/// Every readable label, oldest first.
pub fn read(db: &Path) -> Vec<Label> {
    load(db).unwrap_or_default()
}

/// Apply one edit: `{start_unix, end_unix, label}` names a span, `{start_unix, end_unix,
/// reset: true}` forgets what was said about it. `replaces: [start, end]` names the span as it
/// was before the wearer moved its edges.
pub fn write(db: &Path, edit: &Value) -> Result<Value> {
    let (start, end) = edit["start_unix"].as_i64().zip(edit["end_unix"].as_i64()).context("start_unix and end_unix are required")?;
    let length = end.checked_sub(start).unwrap_or(0);
    ensure!((MIN_S..=MAX_S).contains(&length), "an activity must last between 1 minute and 24 hours");
    let mut labels = load(db)?;
    let before = edit["replaces"][0].as_i64().zip(edit["replaces"][1].as_i64());
    labels.retain(|l| !l.same_as(start, end) && !before.is_some_and(|(s, e)| l.same_as(s, e)));
    if edit["reset"].as_bool() != Some(true) {
        let name = canonical(edit["label"].as_str().unwrap_or(""));
        ensure!(!name.is_empty(), "a label is required");
        labels.push(Label { start, end, name });
        labels.sort_by_key(|l| (l.start, l.end));
    }
    let list: Vec<Value> = labels.iter().map(|l| json!({ "start_unix": l.start, "end_unix": l.end, "label": l.name })).collect();
    let path = path(db);
    let tmp = path.with_extension(format!("json.{}.tmp", std::process::id()));
    std::fs::write(&tmp, serde_json::to_vec_pretty(&json!({ "version": 1, "labels": list }))?).context("writing activity_labels.json")?;
    std::fs::rename(&tmp, &path).context("saving activity_labels.json")?;
    Ok(json!({ "ok": true }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn db(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("oura-activity-labels-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("oura.db")
    }
    fn names(db: &Path) -> Vec<(i64, String)> {
        read(db).into_iter().map(|l| (l.start, l.name)).collect()
    }

    #[test]
    fn a_new_answer_replaces_the_old_one_and_reset_forgets_it() {
        let db = db("replace");
        let put = |v: Value| write(&db, &v).unwrap();
        put(json!({ "start_unix": 1000, "end_unix": 2800, "label": "Run" }));
        put(json!({ "start_unix": 2800, "end_unix": 4600, "label": "  Table   Tennis " }));
        assert_eq!(names(&db), [(1000, "running".into()), (2800, "table tennis".into())]);
        put(json!({ "start_unix": 1060, "end_unix": 2800, "label": "none" }));
        assert_eq!(names(&db), [(1060, "none".into()), (2800, "table tennis".into())]);
        put(json!({ "start_unix": 2800, "end_unix": 4600, "reset": true }));
        assert_eq!(names(&db), [(1060, "none".into())]);
    }

    #[test]
    fn moving_the_edges_does_not_leave_the_old_span_behind() {
        let db = db("move");
        write(&db, &json!({ "start_unix": 1000, "end_unix": 2000, "label": "yoga" })).unwrap();
        write(&db, &json!({ "start_unix": 1900, "end_unix": 4000, "label": "yoga", "replaces": [1000, 2000] })).unwrap();
        assert_eq!(names(&db), [(1900, "yoga".into())]);
    }

    #[test]
    fn bad_edits_are_refused_and_a_damaged_file_is_not_overwritten() {
        let db = db("bad");
        for v in [
            json!({ "start_unix": 0, "end_unix": 30, "label": "run" }),
            json!({ "start_unix": 0, "end_unix": 90_000, "label": "run" }),
            json!({ "start_unix": 0, "end_unix": 600, "label": " " }),
            json!({ "start_unix": i64::MIN, "end_unix": i64::MAX, "label": "run" }),
            json!({ "label": "run" }),
        ] {
            assert!(write(&db, &v).is_err(), "{v}");
        }
        std::fs::write(path(&db), "{ half a fi").unwrap();
        assert!(write(&db, &json!({ "start_unix": 0, "end_unix": 600, "label": "run" })).is_err());
        assert_eq!(std::fs::read_to_string(path(&db)).unwrap(), "{ half a fi");
    }
}
