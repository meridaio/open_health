//! Network inputs from the ring's daytime summaries. Must match `features` in
//! `tools/activity_training/sim.py`; `tests/parity.rs` pins the two together.

use crate::Epoch;
use oura_sleep::net::Tensor;

pub const FEATURES: usize = 16;
/// Epochs after which a pulse reading says nothing about now (10 min).
const STALE: f64 = 20.0;

/// Mean over the `2k + 1` epochs around each one, fewer at the ends.
fn rolling(v: &[f64], k: usize) -> Vec<f64> {
    let mut sum = vec![0.0];
    for x in v {
        sum.push(sum[sum.len() - 1] + x);
    }
    (0..v.len())
        .map(|i| {
            let (a, b) = (i.saturating_sub(k), (i + k + 1).min(v.len()));
            (sum[b] - sum[a]) / (b - a) as f64
        })
        .collect()
}

/// Every epoch's nearest earlier reading (or later, when `back`) and its weight.
fn nearest(pulse: &[Option<f64>], back: bool) -> Vec<(f64, f64)> {
    let mut out = vec![(0.0, 0.0); pulse.len()];
    let mut seen: Option<(f64, f64)> = None;
    let order: Box<dyn Iterator<Item = usize>> = if back { Box::new((0..pulse.len()).rev()) } else { Box::new(0..pulse.len()) };
    for i in order {
        seen = match pulse[i] {
            Some(bpm) => Some((bpm, 0.0)),
            None => seen.map(|(bpm, age)| (bpm, age + 1.0)),
        };
        if let Some((bpm, age)) = seen.filter(|s| s.1 <= STALE) {
            out[i] = (bpm, 1.0 / (1.0 + age));
        }
    }
    out
}

/// `[FEATURES][epochs]`. `rest` is the wearer's resting heart rate.
pub fn build(day: &[Epoch], rest: f64) -> Tensor {
    let n = day.len();
    let have: Vec<f64> = day.iter().map(|e| f64::from(u8::from(e.motion.is_some()))).collect();
    let secs: Vec<f64> = day.iter().map(|e| e.motion.map_or(0.0, |m| m.seconds)).collect();
    // direction and length of the mean acceleration: a steady hand keeps both
    let (mut dir, mut len) = (vec![[0.0; 3]; n], vec![0.0; n]);
    for (i, m) in day.iter().enumerate().filter_map(|(i, e)| Some((i, e.motion?))) {
        len[i] = m.gravity.iter().map(|g| g * g).sum::<f64>().sqrt();
        dir[i] = m.gravity.map(|g| g / len[i].max(1e-3));
    }
    let turn = |i: usize, k: usize| -> f64 {
        if i < k || have[i] * have[i - k] == 0.0 {
            return 0.0;
        }
        let cos: f64 = dir[i].iter().zip(&dir[i - k]).map(|(a, b)| a * b).sum();
        1.0 - cos.clamp(-1.0, 1.0)
    };
    let steady: Vec<Vec<f64>> = (0..3).map(|a| rolling(&dir.iter().map(|d| d[a]).collect::<Vec<_>>(), 5)).collect();
    let effort: Vec<f64> = day.iter().map(|e| e.met.unwrap_or(1.0).clamp(0.9, 20.0).ln()).collect();
    let mean = rolling(&effort, 5);
    let square = rolling(&effort.iter().map(|x| x * x).collect::<Vec<_>>(), 5);
    let busy = rolling(&secs, 5);
    let pulse: Vec<Option<f64>> = day.iter().map(|e| e.pulse).collect();
    let (before, after) = (nearest(&pulse, false), nearest(&pulse, true));

    let mut x = Tensor::zeros(FEATURES, n);
    for i in 0..n {
        let ((p, wp), (q, wq)) = (before[i], after[i]);
        let seen = wp + wq > 0.0;
        let bpm = (p * wp + q * wq) / (wp + wq).max(1e-9);
        let row: [f64; FEATURES] = [
            have[i],
            secs[i] / 15.0 - 1.0,
            len[i] * 2.0 - 1.0,
            turn(i, 1) * 2.0,
            turn(i, 2) * 2.0,
            turn(i, 10) * 2.0,
            steady.iter().map(|s| s[i] * s[i]).sum::<f64>().sqrt() * 2.0 - 1.0,
            f64::from(u8::from(day[i].met.is_some())),
            effort[i],
            (effort[i] - 1.6).max(0.0),
            mean[i],
            (square[i] - mean[i] * mean[i]).max(0.0).sqrt() * 3.0,
            f64::from(u8::from(seen)),
            if seen { ((bpm - rest) / 50.0).clamp(-1.0, 3.0) } else { 0.0 },
            wp.max(wq),
            busy[i] / 15.0 - 1.0,
        ];
        for (f, v) in row.into_iter().enumerate() {
            x.data[f * n + i] = v as f32;
        }
    }
    x
}
