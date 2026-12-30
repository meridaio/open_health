//! Learning from the wearer.
//!
//! Each correction is a lesson: how that stretch looked to the network, and what the wearer
//! called it. A new stretch that looks alike borrows the name. The network's own weights never
//! change, so one odd correction cannot spoil the rest, and removing it undoes it completely.

use crate::segment::{Scores, KINDS};

/// Dimensions of a [`Look`].
pub const LOOK: usize = 16;
/// How a stretch looks, on axes where one person's repeats of one activity lie about 1 apart.
pub type Look = [f32; LOOK];

/// What the network calls each kind; `none` first.
pub const NAMES: [&str; KINDS] = ["none", "walking", "running", "cycling", "strength training", "sport", "cardio machine"];
/// How much one identical-looking lesson outweighs the network, whose scores add up to 1.
/// Measured in `tools/activity_training/personal.py`: more teaches faster, but renames other
/// activities too.
const TRUST: f64 = 4.0;

#[derive(Clone, Debug)]
pub struct Lesson {
    pub name: String,
    pub look: Look,
}

/// Names with their probabilities, likeliest first. `none` means no activity.
pub fn names(scores: &Scores, look: &Look, lessons: &[Lesson]) -> Vec<(String, f64)> {
    let mut out: Vec<(String, f64)> = NAMES.iter().zip(scores).map(|(n, s)| (n.to_string(), *s)).collect();
    for l in lessons {
        let far: f64 = l.look.iter().zip(look).map(|(a, b)| f64::from(a - b).powi(2)).sum();
        // e-fold per unit of squared distance per dimension; repeats of one activity lie about 1 apart
        let say = TRUST * (-far / LOOK as f64).exp();
        match out.iter_mut().find(|(n, _)| *n == l.name) {
            Some(o) => o.1 += say,
            None => out.push((l.name.clone(), say)),
        }
    }
    let total: f64 = out.iter().map(|o| o.1).sum();
    out.iter_mut().for_each(|o| o.1 /= total.max(1e-9));
    out.sort_by(|a, b| b.1.total_cmp(&a.1));
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const SPORTY: Scores = [0.1, 0.1, 0.0, 0.0, 0.1, 0.6, 0.1];
    fn lesson(name: &str, at: f32) -> Lesson {
        Lesson { name: name.into(), look: [at; LOOK] }
    }

    #[test]
    fn the_wearers_name_wins_for_lookalikes_and_leaves_the_rest_alone() {
        let lessons = [lesson("padel", 0.0)];
        assert_eq!(names(&SPORTY, &[0.0; LOOK], &[])[0].0, "sport");
        assert_eq!(names(&SPORTY, &[0.2; LOOK], &lessons)[0].0, "padel");
        assert_eq!(names(&SPORTY, &[4.0; LOOK], &lessons)[0].0, "sport");
    }

    #[test]
    fn a_rejected_detection_teaches_and_later_answers_can_overrule_it() {
        let mut lessons = vec![lesson("none", 0.0)];
        assert_eq!(names(&SPORTY, &[0.1; LOOK], &lessons)[0].0, "none");
        lessons.extend([lesson("sport", 0.0), lesson("sport", 0.0)]);
        let n = names(&SPORTY, &[0.1; LOOK], &lessons);
        assert_eq!(n[0].0, "sport");
        assert!((n.iter().map(|n| n.1).sum::<f64>() - 1.0).abs() < 1e-9);
    }
}
