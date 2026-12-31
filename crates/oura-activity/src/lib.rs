//! Activities from a ring's daytime movement, effort and pulse summaries.
//!
//! A small convolutional network, trained from scratch on public wrist recordings, reads the
//! day in 30 s steps. It contains nothing from Oura's own models. On top of it, [`personal`]
//! learns from what the wearer says their activities were.
//! `docs/algorithms/open-activity-detection.md` has the data, the measured accuracy and the
//! known limits; `tools/activity_training/` rebuilds it.

pub mod features;
pub mod net;
pub mod personal;
pub mod segment;

use oura_sleep::net::{BadWeights, Reader, Tensor};
use personal::{Look, LOOK};
use segment::{Scores, Segment};
use std::sync::OnceLock;

/// Names the weights, so stored results from an older model are not reused.
pub const MODEL: &str = "open-activity-1";
/// Seconds per epoch.
pub const EPOCH_S: i64 = 30;
static WEIGHTS: &[u8] = include_bytes!("../data/open_activity.bin");

/// The ring's movement summary of one epoch.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Motion {
    /// Mean acceleration on the ring's three axes, in g.
    pub gravity: [f64; 3],
    /// Seconds of the 30 with movement.
    pub seconds: f64,
}

/// What the ring reported for one 30 s step; `None` where it sent nothing.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Epoch {
    pub motion: Option<Motion>,
    pub met: Option<f64>,
    /// Beats per minute.
    pub pulse: Option<f64>,
}

struct Model {
    net: net::Net,
    centre: Vec<f32>,
    axes: Vec<f32>, // [LOOK][width]
}

fn parse(blob: &[u8]) -> Result<Model, BadWeights> {
    let mut r = Reader(blob);
    let (size, width) = (r.u32()?, r.u32()?);
    let (weights, rest) = r.0.split_at_checked(size).ok_or(BadWeights("truncated"))?;
    let net = net::Net::from_bytes(weights)?;
    let floats: Vec<f32> = rest.chunks_exact(4).map(|b| f32::from_le_bytes([b[0], b[1], b[2], b[3]])).collect();
    if width == 0 || floats.len() != width * (LOOK + 1) || rest.len() % 4 != 0 {
        return Err(BadWeights("bad shape"));
    }
    Ok(Model { net, centre: floats[..width].to_vec(), axes: floats[width..].to_vec() })
}

fn model() -> &'static Model {
    static MODEL: OnceLock<Model> = OnceLock::new();
    MODEL.get_or_init(|| parse(WEIGHTS).expect("bundled activity weights"))
}

/// A stretch of time after the network has read it.
pub struct Reading {
    scores: Vec<Scores>,
    hidden: Tensor,
}

/// Read a continuous stretch. `rest` is the wearer's resting heart rate.
pub fn read(day: &[Epoch], rest: f64) -> Reading {
    let r = model().net.read(&features::build(day, rest));
    Reading { scores: r.probabilities.iter().map(segment::group).collect(), hidden: r.hidden }
}

impl Reading {
    /// Everything that may be an activity. Whether it is one is for [`personal::names`] to say.
    pub fn candidates(&self) -> Vec<Segment> {
        segment::candidates(&self.scores)
    }

    /// Mean probability of each kind over `[start, end)`.
    pub fn scores(&self, start: usize, end: usize) -> Scores {
        segment::mean(&self.scores[start..end])
    }

    pub fn look(&self, start: usize, end: usize) -> Look {
        let m = model();
        let width = m.centre.len();
        let n = (end - start).max(1) as f32;
        let mean: Vec<f32> = (0..width).map(|c| self.hidden.row(c)[start..end].iter().sum::<f32>() / n - m.centre[c]).collect();
        std::array::from_fn(|d| m.axes[d * width..(d + 1) * width].iter().zip(&mean).map(|(a, v)| a * v).sum())
    }
}
