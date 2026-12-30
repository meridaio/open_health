//! From per-epoch probabilities to activities with a start and an end. Must match
//! `tools/activity_training/segment.py`, which measured these constants.

use crate::net::OUTPUTS;

/// Nothing (still, in a vehicle, or merely busy), then the six kinds of activity.
pub const KINDS: usize = 7;
/// Evidence, in nats, that a change of activity must add up to.
const SWITCH: f64 = 6.0;
/// Longest pause that stays inside an activity, and longest stretch of another activity.
const PAUSE: usize = 6;
const DETOUR: usize = 8;
/// Shortest activity worth reporting, by kind, in 30 s epochs.
const SHORTEST: [usize; KINDS] = [0, 20, 14, 16, 20, 20, 16];
/// How much "nothing" is played down when looking for activities the network doubts.
const DOUBT: f64 = 0.2;

pub type Scores = [f64; KINDS];

/// A stretch of one kind of activity, `[start, end)` in epochs.
#[derive(Clone, Debug, PartialEq)]
pub struct Segment {
    pub start: usize,
    pub end: usize,
    /// Mean probability of each kind over the stretch.
    pub scores: Scores,
}

pub fn group(p: &[f32; OUTPUTS]) -> Scores {
    let p = p.map(f64::from);
    [p[0] + p[1] + p[2], p[3], p[4], p[5], p[6], p[7], p[8]]
}

pub fn mean(scores: &[Scores]) -> Scores {
    std::array::from_fn(|k| scores.iter().map(|s| s[k]).sum::<f64>() / scores.len().max(1) as f64)
}

/// Largest value, the first of equals.
pub fn best(v: &[f64]) -> usize {
    (1..v.len()).fold(0, |b, i| if v[i] > v[b] { i } else { b })
}

/// The likeliest sequence of kinds when every change costs [`SWITCH`].
fn path(scores: &[Scores], doubt: f64) -> Vec<usize> {
    let log = |s: &Scores| -> Scores { std::array::from_fn(|k| (s[k] * if k == 0 { doubt } else { 1.0 }).clamp(1e-4, 1.0).ln()) };
    let Some(first) = scores.first() else { return Vec::new() };
    let mut total = log(first);
    let mut from = vec![[0usize; KINDS]; scores.len()];
    for (t, s) in scores.iter().enumerate().skip(1) {
        let (top, l) = (best(&total), log(s));
        let switched = total[top] - SWITCH;
        for k in 0..KINDS {
            let stay = total[k] >= switched;
            from[t][k] = if stay { k } else { top };
            total[k] = if stay { total[k] } else { switched } + l[k];
        }
    }
    let mut out = vec![best(&total); scores.len()];
    for t in (1..scores.len()).rev() {
        out[t - 1] = from[t][out[t]];
    }
    out
}

fn runs(path: &[usize]) -> Vec<(usize, usize, usize)> {
    let mut out: Vec<(usize, usize, usize)> = Vec::new();
    for (i, &k) in path.iter().enumerate() {
        match out.last_mut() {
            Some(r) if r.0 == k => r.2 = i + 1,
            _ => out.push((k, i, i + 1)),
        }
    }
    out
}

/// Give a short pause or detour to the activity on both sides of it.
fn tidy(path: &mut [usize]) {
    loop {
        let r = runs(path);
        let gap = r.windows(3).find(|w| w[0].0 == w[2].0 && w[0].0 > 0 && w[1].2 - w[1].1 <= if w[1].0 == 0 { PAUSE } else { DETOUR });
        let Some(w) = gap else { return };
        path[w[1].1..w[1].2].fill(w[0].0);
    }
}

fn cut(scores: &[Scores], doubt: f64) -> Vec<Segment> {
    let mut path = path(scores, doubt);
    tidy(&mut path);
    runs(&path)
        .into_iter()
        .filter(|r| r.0 > 0)
        .map(|(_, start, end)| Segment { start, end, scores: mean(&scores[start..end]) })
        .filter(|s| s.end - s.start >= SHORTEST[best(&s.scores[1..]) + 1])
        .collect()
}

/// Every stretch that may be an activity: the ones the network finds likely, then the
/// ones it doubts, which only the wearer's own corrections can bring to light.
pub fn candidates(scores: &[Scores]) -> Vec<Segment> {
    let mut out = cut(scores, 1.0);
    let sure = out.len();
    for s in cut(scores, DOUBT) {
        if out[..sure].iter().all(|o| s.end <= o.start || o.end <= s.start) {
            out.push(s);
        }
    }
    out.sort_by_key(|s| s.start);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn timeline(parts: &[(usize, usize, f64)]) -> Vec<Scores> {
        let one = |k: usize, p: f64| -> Scores { std::array::from_fn(|i| if i == k { p } else { (1.0 - p) / (KINDS - 1) as f64 }) };
        parts.iter().flat_map(|&(k, n, p)| vec![one(k, p); n]).collect()
    }
    fn spans(s: &[Segment]) -> Vec<(usize, usize, usize)> {
        s.iter().map(|s| (best(&s.scores), s.start, s.end)).collect()
    }

    #[test]
    fn a_traffic_light_and_a_walk_break_stay_inside_the_run() {
        let t = timeline(&[(0, 60, 0.9), (2, 30, 0.9), (0, 5, 0.9), (2, 20, 0.9), (1, 7, 0.9), (2, 20, 0.9), (0, 60, 0.9)]);
        assert_eq!(spans(&candidates(&t)), [(2, 60, 142)]);
    }

    #[test]
    fn short_or_flickering_stretches_are_not_activities() {
        let t = timeline(&[(0, 60, 0.9), (1, 12, 0.9), (0, 60, 0.9), (3, 1, 0.6), (0, 60, 0.9)]);
        assert!(candidates(&t).is_empty());
        assert!(candidates(&[]).is_empty());
    }

    #[test]
    fn a_doubtful_stretch_is_kept_as_a_candidate_with_its_honest_score() {
        let mut t = timeline(&[(0, 60, 0.95)]);
        t.extend(vec![[0.6, 0.0, 0.0, 0.4, 0.0, 0.0, 0.0]; 60]);
        t.extend(timeline(&[(0, 60, 0.95)]));
        let c = candidates(&t);
        assert_eq!(c.len(), 1);
        assert_eq!((c[0].start, c[0].end), (60, 120));
        assert!((c[0].scores[0] - 0.6).abs() < 1e-9);
    }
}
