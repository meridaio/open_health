//! Model inputs from one night of beats and motion.
//!
//! This is the same arithmetic as `tools/sleep_training/feats.py`, which built the
//! inputs the network was trained on. Change both together: `tests/parity.rs` compares
//! them on a synthetic night.

use crate::net::Tensor;
use std::f64::consts::PI;

/// Pulse samples per 30 s epoch (2 Hz).
pub const SAMPLES: usize = 60;
const HZ: f64 = 2.0;
/// Spectral window: 256 samples, 128 s, so a bin is 1/128 Hz.
const WINDOW: usize = 256;
/// Per-epoch features handed to the network.
pub const FEATURES: usize = 35;
/// Longest hole between accepted beats that is still interpolated, seconds.
const MAX_GAP_S: f64 = 5.0;

/// Drop beats outside 300–2000 ms and beats more than 25 % away from the median of
/// their 11-beat neighbourhood. `beats` is (interval midpoint in s, interval in ms).
pub fn clean(beats: &[(f64, f64)]) -> Vec<(f64, f64)> {
    let kept: Vec<(f64, f64)> = beats.iter().copied().filter(|b| (300.0..=2000.0).contains(&b.1)).collect();
    if kept.len() < 30 {
        return Vec::new();
    }
    (0..kept.len())
        .filter(|&i| {
            let mut w: Vec<f64> = kept[i.saturating_sub(5)..(i + 6).min(kept.len())].iter().map(|b| b.1).collect();
            let m = median(&mut w);
            (kept[i].1 - m).abs() <= 0.25 * m
        })
        .map(|i| kept[i])
        .collect()
}

/// Linear-interpolated quantile of sorted values.
fn quantile(sorted: &[f64], q: f64) -> f64 {
    let p = q * (sorted.len() - 1) as f64;
    let (i, f) = (p.floor() as usize, p.fract());
    let hi = sorted[(i + 1).min(sorted.len() - 1)];
    sorted[i] + (hi - sorted[i]) * f
}
fn median(v: &mut [f64]) -> f64 {
    v.sort_by(f64::total_cmp);
    quantile(v, 0.5)
}
/// Robust z-score over the night, clipped to ±5. Missing values become 0.
fn robust_z(v: &[f64]) -> Vec<f64> {
    let mut f: Vec<f64> = v.iter().copied().filter(|x| x.is_finite()).collect();
    if f.len() < 10 {
        return vec![0.0; v.len()];
    }
    f.sort_by(f64::total_cmp);
    let mid = quantile(&f, 0.5);
    let sd = ((quantile(&f, 0.75) - quantile(&f, 0.25)) / 1.349).max(1e-3);
    v.iter().map(|x| if x.is_finite() { ((x - mid) / sd).clamp(-5.0, 5.0) } else { 0.0 }).collect()
}
fn or_zero(v: f64) -> f64 {
    if v.is_finite() { v } else { 0.0 }
}

/// Masked mean of `v` over `[i - half, i + half]`, NaN where nothing is valid.
struct Rolling {
    sum: Vec<f64>,
    count: Vec<f64>,
}
impl Rolling {
    fn new(v: impl Iterator<Item = f64>, mask: &[bool]) -> Self {
        let (mut sum, mut count) = (vec![0.0], vec![0.0]);
        for (x, &m) in v.zip(mask) {
            sum.push(sum[sum.len() - 1] + if m { x } else { 0.0 });
            count.push(count[count.len() - 1] + if m { 1.0 } else { 0.0 });
        }
        Rolling { sum, count }
    }
    fn mean(&self, i: usize, half: usize) -> f64 {
        let (a, b) = (i.saturating_sub(half), (i + half + 1).min(self.sum.len() - 1));
        let n = self.count[b] - self.count[a];
        if n > 0.0 { (self.sum[b] - self.sum[a]) / n } else { f64::NAN }
    }
}

/// In-place radix-2 FFT.
fn fft(re: &mut [f64], im: &mut [f64]) {
    let n = re.len();
    let mut j = 0;
    for i in 1..n {
        let mut bit = n >> 1;
        while j & bit != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j |= bit;
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }
    let mut len = 2;
    while len <= n {
        let step = -2.0 * PI / len as f64;
        for start in (0..n).step_by(len) {
            for k in 0..len / 2 {
                let (s, c) = (step * k as f64).sin_cos();
                let (a, b) = (start + k, start + k + len / 2);
                let (tr, ti) = (re[b] * c - im[b] * s, re[b] * s + im[b] * c);
                (re[b], im[b]) = (re[a] - tr, im[a] - ti);
                (re[a], im[a]) = (re[a] + tr, im[a] + ti);
            }
        }
        len *= 2;
    }
}

/// Epochs since the last movement (forwards) or until the next one (backwards).
fn since_movement(active: impl Iterator<Item = bool>) -> Vec<f64> {
    let mut run = 20.0f64;
    active
        .map(|a| {
            run = if a { 0.0 } else { (run + 1.0).min(60.0) };
            run
        })
        .collect()
}

/// Build the network inputs for `epochs` 30 s epochs.
///
/// * `beats`: cleaned `(midpoint_s, interval_ms)` in time order, seconds from epoch 0.
/// * `motion`: per epoch `[MAD tmean, max, iqr (g), angle change tmean, max, iqr (deg)]`.
pub fn build(beats: &[(f64, f64)], motion: &[Option<[f64; 6]>], epochs: usize, age: Option<f64>) -> (Tensor, Tensor) {
    let n = epochs * SAMPLES;
    let mut y = vec![0.0f64; n];
    let mut mask = vec![false; n];
    // beat-to-beat differences: (time, running sum of d², running count)
    let mut diff_t = Vec::new();
    let (mut diff_sum, mut diff_n) = (vec![0.0f64], vec![0.0f64]);
    if beats.len() >= 30 {
        let log: Vec<f64> = beats.iter().map(|b| b.1.ln()).collect();
        let last = beats.len() - 1;
        let mut j = 1;
        for i in 0..n {
            let t = (i as f64 + 0.5) / HZ;
            while j < last && beats[j].0 < t {
                j += 1;
            }
            let (a, b) = (beats[j - 1].0, beats[j].0);
            mask[i] = b - a <= MAX_GAP_S && t >= beats[0].0 - 1.0 && t <= beats[last].0 + 1.0;
            if mask[i] {
                let f = if b > a { ((t - a) / (b - a)).clamp(0.0, 1.0) } else { 1.0 };
                y[i] = log[j - 1] + (log[j] - log[j - 1]) * f;
            }
        }
        let mut valid: Vec<f64> = y.iter().zip(&mask).filter(|(_, &m)| m).map(|(v, _)| *v).collect();
        let base = if valid.is_empty() { 0.0 } else { median(&mut valid) };
        y.iter_mut().zip(&mask).filter(|(_, &m)| m).for_each(|(v, _)| *v -= base);
        for w in beats.windows(2) {
            let together = w[1].0 - w[0].0 <= 2.0;
            diff_t.push((w[0].0 + w[1].0) / 2.0);
            diff_sum.push(diff_sum[diff_sum.len() - 1] + if together { (w[1].1 - w[0].1).powi(2) } else { 0.0 });
            diff_n.push(diff_n[diff_n.len() - 1] + if together { 1.0 } else { 0.0 });
        }
    }
    let log_rmssd = |centre: f64, half: f64| {
        let a = diff_t.partition_point(|t| *t < centre - half);
        let b = diff_t.partition_point(|t| *t < centre + half);
        let k = diff_n[b] - diff_n[a];
        if k >= 10.0 { 0.5 * ((diff_sum[b] - diff_sum[a]) / k).max(1.0).ln() } else { f64::NAN }
    };

    let level = Rolling::new(y.iter().copied(), &mask);
    let square = Rolling::new(y.iter().map(|v| v * v), &mask);
    let all = vec![true; n];
    let cover = Rolling::new(mask.iter().map(|&m| f64::from(u8::from(m))), &all);
    let hann: Vec<f64> = (0..WINDOW).map(|i| 0.5 - 0.5 * (2.0 * PI * i as f64 / WINDOW as f64).cos()).collect();

    let mut trend: [Vec<f64>; 4] = Default::default();
    let mut hrv: [Vec<f64>; 10] = Default::default();
    let mut coverage = Vec::with_capacity(epochs);
    let (mut re, mut im) = (vec![0.0; WINDOW], vec![0.0; WINDOW]);
    for e in 0..epochs {
        let (centre, c) = (e as f64 * 30.0 + 15.0, e * SAMPLES + SAMPLES / 2);
        let (m30, m300, m1200) = (level.mean(c, 30), level.mean(c, 300), level.mean(c, 1200));
        // not `f64::max`, which would turn a missing window into a flat one
        let sd = |half: usize, m: f64| if m.is_nan() { m } else { (square.mean(c, half) - m * m).max(0.0).sqrt() };
        for (t, v) in trend.iter_mut().zip([m30, m300, m30 - m300, m300 - m1200]) {
            t.push(or_zero(v * 5.0).clamp(-5.0, 5.0));
        }
        // 128 s spectrum of the heart-rate series, holes held at the local mean
        let at = |i: usize| (c + i).checked_sub(WINDOW / 2).filter(|&k| k < n && mask[k]).map(|k| y[k]);
        let (sum, k) = (0..WINDOW).filter_map(at).fold((0.0, 0usize), |(s, k), v| (s + v, k + 1));
        let mean = sum / k.max(1) as f64;
        let mut spectral = [f64::NAN; 6];
        if k >= WINDOW / 2 {
            for i in 0..WINDOW {
                re[i] = at(i).map_or(0.0, |v| v - mean) * hann[i];
                im[i] = 0.0;
            }
            fft(&mut re, &mut im);
            let p: Vec<f64> = (0..=WINDOW / 2).map(|i| re[i] * re[i] + im[i] * im[i]).collect();
            let band = |a: usize, b: usize| p[a..b].iter().sum::<f64>();
            let hf = band(19, 55);
            let peak = (20..55).fold(19, |best, i| if p[i] > p[best] { i } else { best });
            let ln = |v: f64| (v + 1e-6).ln();
            let (lvlf, llf, lhf) = (ln(band(1, 6)), ln(band(6, 19)), ln(hf));
            spectral = [lvlf, llf, lhf, llf - lhf, peak as f64 / 128.0, band(peak - 1, peak + 2) / (hf + 1e-6)];
        }
        let row = [log_rmssd(centre, 30.0), log_rmssd(centre, 150.0), (sd(30, m30) + 1e-3).ln(), (sd(300, m300) + 1e-3).ln()];
        for (h, v) in hrv.iter_mut().zip(row.into_iter().chain(spectral)) {
            h.push(v);
        }
        coverage.push(cover.mean(c, 30));
    }

    let mut cols: Vec<Vec<f64>> = trend.into();
    cols.extend(hrv.iter().map(|h| robust_z(h)));
    cols.push(hrv[1].iter().map(|v| or_zero(v - 3.4)).collect());
    cols.push(hrv[7].iter().map(|v| or_zero(v / 2.0)).collect());
    cols.push(hrv[8].iter().map(|v| or_zero((v - 0.25) * 10.0)).collect());
    cols.push(hrv[9].iter().map(|v| or_zero((v - 0.4) * 3.0)).collect());
    cols.push(coverage);
    cols.extend(motion_columns(motion, epochs));
    let len = epochs as f64;
    cols.push((0..epochs).map(|i| i as f64 / 1000.0).collect());
    cols.push((0..epochs).map(|i| ((len - i as f64) / 200.0).min(2.0)).collect());
    cols.push(vec![len / 1000.0; epochs]);
    cols.push(vec![age.map_or(0.0, |a| (a - 45.0) / 20.0); epochs]);
    cols.push(vec![if age.is_some() { 1.0 } else { 0.0 }; epochs]);
    debug_assert_eq!(cols.len(), FEATURES);

    let mut pulse = Tensor::zeros(2, n);
    for i in 0..n {
        pulse.data[i] = (y[i] * 5.0).clamp(-5.0, 5.0) as f32;
        pulse.data[n + i] = if mask[i] { 1.0 } else { 0.0 };
    }
    let feat = Tensor { ch: FEATURES, len: epochs, data: cols.iter().flatten().map(|v| *v as f32).collect() };
    (pulse, feat)
}

fn motion_columns(motion: &[Option<[f64; 6]>], epochs: usize) -> Vec<Vec<f64>> {
    // One common noise floor, so a quieter sensor does not read as more movement.
    const FLOOR: [f64; 6] = [0.005, 0.005, 0.0005, 0.3, 0.3, 0.21];
    const SOFT: [f64; 6] = [0.002, 0.002, 0.002, 0.05, 0.05, 0.05];
    let at = |i: usize| motion.get(i).copied().flatten().filter(|m| m.iter().all(|v| v.is_finite()));
    let logs: Vec<Option<[f64; 6]>> =
        (0..epochs).map(|i| at(i).map(|m| std::array::from_fn(|k| (m[k].max(0.0).hypot(FLOOR[k]) + SOFT[k]).ln()))).collect();
    let present = logs.iter().flatten().count() >= 20;
    let ok: Vec<bool> = logs.iter().map(|l| present && l.is_some()).collect();
    // each statistic relative to this night's own quiet level (30th percentile)
    let mut cols: Vec<Vec<f64>> = (0..6)
        .map(|k| {
            if !present {
                return vec![0.0; epochs];
            }
            let mut v: Vec<f64> = logs.iter().flatten().map(|l| l[k]).collect();
            v.sort_by(f64::total_cmp);
            let quiet = quantile(&v, 0.3);
            logs.iter().map(|l| l.map_or(0.0, |l| l[k] - quiet).clamp(-1.0, 6.0)).collect()
        })
        .collect();
    let active: Vec<bool> = (0..epochs).map(|i| cols[1][i] > 1.0 || cols[4][i] > 1.5).collect();
    let since = since_movement(active.iter().copied());
    let mut until = since_movement(active.iter().rev().copied());
    until.reverse();
    let rate = Rolling::new(active.iter().map(|&a| f64::from(u8::from(a))), &ok);
    let gate = |i: usize, v: f64| if ok[i] { or_zero(v) } else { 0.0 };
    cols.push((0..epochs).map(|i| gate(i, since[i].ln_1p() / 2.0)).collect());
    cols.push((0..epochs).map(|i| gate(i, until[i].ln_1p() / 2.0)).collect());
    cols.push((0..epochs).map(|i| gate(i, rate.mean(i, 10))).collect());
    cols.push((0..epochs).map(|i| gate(i, rate.mean(i, 30))).collect());
    cols.push(ok.iter().map(|&m| if m { 1.0 } else { 0.0 }).collect());
    cols
}
