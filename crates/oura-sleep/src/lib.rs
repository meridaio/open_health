//! Sleep stages from a ring's heartbeats and movement.
//!
//! A small convolutional network, trained from scratch on public nights that were
//! scored by technicians from brain-wave recordings (polysomnography). It contains
//! nothing from Oura's own models. `docs/algorithms/open-sleep-staging.md` has the data,
//! the measured accuracy and the known limits; `tools/sleep_training/` rebuilds it.

pub mod features;
pub mod net;

use std::sync::OnceLock;

/// Names the weights, so stored results from an older model are not reused.
pub const MODEL: &str = "open-sleep-2";
static WEIGHTS: &[u8] = include_bytes!("../data/open_sleep.bin");

/// Fewer epochs than this (20 min) is not staged.
pub const MIN_EPOCHS: usize = 40;
/// Share of the night that must have usable heartbeats.
pub const MIN_PULSE_COVERAGE: f64 = 0.4;

/// One sleep window. Times are seconds from its start.
#[derive(Clone, Debug, Default)]
pub struct Night {
    /// Number of 30 s epochs in the window.
    pub epochs: usize,
    /// `(midpoint_s, interval_ms)` of every heartbeat interval, in time order.
    pub beats: Vec<(f64, f64)>,
    /// Per epoch: trimmed mean, maximum and interquartile range over its 5 s windows of
    /// the acceleration's mean absolute deviation (g), then of the change in arm angle
    /// (degrees). `None` where the ring sent nothing.
    pub motion: Vec<Option<[f64; 6]>>,
    pub age: Option<f64>,
}

impl Night {
    /// FNV-1a over the inputs, to recognise a night that was already staged.
    pub fn fingerprint(&self) -> u64 {
        let mut h = 0xcbf2_9ce4_8422_2325u64;
        let mut add = |x: f64| x.to_bits().to_le_bytes().iter().for_each(|b| h = (h ^ u64::from(*b)).wrapping_mul(0x0100_0000_01b3));
        add(self.epochs as f64);
        add(self.age.unwrap_or(-1.0));
        self.beats.iter().for_each(|b| {
            add(b.0);
            add(b.1);
        });
        self.motion.iter().for_each(|m| match m {
            Some(m) => m.iter().for_each(|v| add(*v)),
            None => add(-1.0),
        });
        h
    }
}

/// A staged night.
#[derive(Clone, Debug)]
pub struct Staging {
    /// One code per epoch: 1 deep, 2 light, 3 REM, 4 awake.
    pub stages: Vec<i64>,
    /// Probability of deep, light, REM and awake for each epoch.
    pub probabilities: Vec<[f32; 4]>,
    /// Mean probability of the stage that was chosen.
    pub confidence: f64,
}

/// Stage a night, or `None` when it is too short or has too few usable heartbeats.
pub fn stage(night: &Night) -> Option<Staging> {
    if night.epochs < MIN_EPOCHS {
        return None;
    }
    let beats = features::clean(&night.beats);
    let end = night.epochs as f64 * 30.0;
    let covered: f64 = beats.iter().filter(|b| (0.0..=end).contains(&b.0)).map(|b| b.1 / 1000.0).sum();
    if covered < MIN_PULSE_COVERAGE * end {
        return None;
    }
    let (pulse, feat) = features::build(&beats, &night.motion, night.epochs, night.age);
    static NET: OnceLock<net::Net> = OnceLock::new();
    let net = NET.get_or_init(|| net::Net::from_bytes(WEIGHTS).expect("bundled sleep weights"));
    // network order is wake, N1, N2, N3, REM; N1 and N2 are both light sleep
    let probabilities: Vec<[f32; 4]> =
        net.probabilities(pulse, &feat).iter().map(|p| [p[3], p[1] + p[2], p[4], p[0]]).collect();
    let mut sum = 0.0;
    let stages = probabilities
        .iter()
        .map(|p| {
            let best = (1..4).fold(0, |b, i| if p[i] > p[b] { i } else { b });
            sum += f64::from(p[best]);
            best as i64 + 1
        })
        .collect();
    Some(Staging { stages, probabilities, confidence: sum / night.epochs as f64 })
}
