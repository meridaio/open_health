//! Inference for the staging network: three strided convolutions over the 2 Hz pulse
//! series, joined with the per-epoch features, then a dilated residual stack.
//!
//! Plain Rust with no ML runtime, so the same code runs in the dashboard and on iOS.
//! Tensors are `[channel][time]` in one flat buffer. The layer order and the blob
//! layout are written by `tools/sleep_training/export.py`.

use std::fmt;

const MAGIC: &[u8; 4] = b"OSLP";
const VERSION: u32 = 1;
/// Dilation of each residual block, in 30 s epochs.
const DILATIONS: [usize; 12] = [1, 2, 4, 8, 16, 32, 1, 2, 4, 8, 16, 32];
/// Network outputs: wake, N1, N2, N3, REM.
pub const OUTPUTS: usize = 5;

/// Why a weights blob was rejected.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BadWeights(pub &'static str);
impl fmt::Display for BadWeights {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "model weights: {}", self.0)
    }
}
impl std::error::Error for BadWeights {}

/// A `[channels][len]` buffer.
#[derive(Clone)]
pub struct Tensor {
    pub ch: usize,
    pub len: usize,
    pub data: Vec<f32>,
}
impl Tensor {
    pub fn zeros(ch: usize, len: usize) -> Self {
        Tensor { ch, len, data: vec![0.0; ch * len] }
    }
    pub fn row(&self, c: usize) -> &[f32] {
        &self.data[c * self.len..(c + 1) * self.len]
    }
}

/// A 1-D convolution. Shared with `oura-activity`.
pub struct Conv {
    inp: usize,
    out: usize,
    k: usize,
    stride: usize,
    pad: usize,
    dil: usize,
    w: Vec<f32>, // [out][inp][k]
    b: Vec<f32>,
}

impl Conv {
    pub fn run(&self, x: &Tensor) -> Tensor {
        debug_assert_eq!(x.ch, self.inp);
        let span = self.dil * (self.k - 1);
        let len = (x.len + 2 * self.pad).saturating_sub(span + 1) / self.stride + 1;
        let mut y = Tensor::zeros(self.out, len);
        for o in 0..self.out {
            let out = &mut y.data[o * len..(o + 1) * len];
            out.fill(self.b[o]);
            for i in 0..self.inp {
                let row = &x.data[i * x.len..(i + 1) * x.len];
                for k in 0..self.k {
                    let w = self.w[(o * self.inp + i) * self.k + k];
                    // out[t] += w * row[t * stride + k * dil - pad] where that index exists
                    let shift = k * self.dil;
                    let t0 = self.pad.saturating_sub(shift).div_ceil(self.stride);
                    let first = t0 * self.stride + shift - self.pad;
                    if first >= x.len {
                        continue;
                    }
                    let src = &row[first..];
                    if self.stride == 1 {
                        for (a, s) in out[t0..].iter_mut().zip(src) {
                            *a += w * s;
                        }
                    } else {
                        for (a, s) in out[t0..].iter_mut().zip(src.iter().step_by(self.stride)) {
                            *a += w * s;
                        }
                    }
                }
            }
        }
        y
    }
}

/// Layer norm over channels at each time step.
pub struct Norm {
    g: Vec<f32>,
    b: Vec<f32>,
}
impl Norm {
    pub fn run(&self, x: &mut Tensor) {
        let (ch, len) = (x.ch, x.len);
        let mut mean = vec![0f32; len];
        let mut var = vec![0f32; len];
        for c in 0..ch {
            for (m, v) in mean.iter_mut().zip(x.row(c)) {
                *m += v;
            }
        }
        mean.iter_mut().for_each(|m| *m /= ch as f32);
        for c in 0..ch {
            for ((s, m), v) in var.iter_mut().zip(&mean).zip(x.row(c)) {
                *s += (v - m) * (v - m);
            }
        }
        var.iter_mut().for_each(|v| *v = 1.0 / (*v / ch as f32 + 1e-5).sqrt());
        for c in 0..ch {
            let (g, b) = (self.g[c], self.b[c]);
            for ((v, m), s) in x.data[c * len..(c + 1) * len].iter_mut().zip(&mean).zip(&var) {
                *v = (*v - m) * s * g + b;
            }
        }
    }
}

pub fn relu(x: &mut Tensor) {
    x.data.iter_mut().for_each(|v| *v = v.max(0.0));
}
fn concat(a: Tensor, b: &Tensor) -> Tensor {
    debug_assert_eq!(a.len, b.len);
    let mut data = a.data;
    data.extend_from_slice(&b.data);
    Tensor { ch: a.ch + b.ch, len: a.len, data }
}

/// One dilated residual block: norm, five-epoch convolution, ReLU, pointwise mix.
pub struct Block {
    norm: Norm,
    wide: Conv,
    point: Conv,
}
impl Block {
    /// `z += f(z)`.
    pub fn run(&self, z: &mut Tensor) {
        let mut y = z.clone();
        self.norm.run(&mut y);
        y = self.wide.run(&y);
        relu(&mut y);
        y = self.point.run(&y);
        z.data.iter_mut().zip(&y.data).for_each(|(a, v)| *a += v);
    }
}

pub struct Net {
    features: usize,
    pulse: Vec<(Conv, Norm)>,
    feat: Conv,
    join: Conv,
    blocks: Vec<Block>,
    norm: Norm,
    head: Conv,
}

/// IEEE half to single.
fn half(h: u16) -> f32 {
    let sign = if h >> 15 == 1 { -1.0f32 } else { 1.0 };
    let (e, m) = ((h >> 10) & 31, (h & 1023) as f32);
    match e {
        0 => sign * m * 2f32.powi(-24),
        31 => f32::NAN,
        _ => sign * (1.0 + m / 1024.0) * 2f32.powi(e as i32 - 15),
    }
}

/// Reads layers in the order they were exported.
pub struct Reader<'a>(pub &'a [u8]);
impl Reader<'_> {
    pub fn u32(&mut self) -> Result<usize, BadWeights> {
        let (a, rest) = self.0.split_at_checked(4).ok_or(BadWeights("truncated"))?;
        self.0 = rest;
        Ok(u32::from_le_bytes([a[0], a[1], a[2], a[3]]) as usize)
    }
    pub fn halves(&mut self, n: usize) -> Result<Vec<f32>, BadWeights> {
        let (a, rest) = self.0.split_at_checked(2 * n).ok_or(BadWeights("truncated"))?;
        self.0 = rest;
        let v: Vec<f32> = a.chunks_exact(2).map(|b| half(u16::from_le_bytes([b[0], b[1]]))).collect();
        if v.iter().all(|x| x.is_finite()) { Ok(v) } else { Err(BadWeights("not finite")) }
    }
    #[allow(clippy::too_many_arguments)]
    pub fn conv(&mut self, inp: usize, out: usize, k: usize, stride: usize, pad: usize, dil: usize) -> Result<Conv, BadWeights> {
        Ok(Conv { inp, out, k, stride, pad, dil, w: self.halves(inp * out * k)?, b: self.halves(out)? })
    }
    pub fn norm(&mut self, ch: usize) -> Result<Norm, BadWeights> {
        Ok(Norm { g: self.halves(ch)?, b: self.halves(ch)? })
    }
    pub fn block(&mut self, ch: usize, dil: usize) -> Result<Block, BadWeights> {
        Ok(Block { norm: self.norm(ch)?, wide: self.conv(ch, ch, 5, 1, 2 * dil, dil)?, point: self.conv(ch, ch, 1, 1, 0, 1)? })
    }
}

/// Softmax of one time step.
pub fn softmax<const N: usize>(l: [f32; N]) -> [f32; N] {
    let top = l.iter().copied().fold(f32::MIN, f32::max);
    let e = l.map(|v| (v - top).exp());
    let sum: f32 = e.iter().sum();
    e.map(|v| v / sum)
}

impl Net {
    pub fn from_bytes(blob: &[u8]) -> Result<Self, BadWeights> {
        let mut r = Reader(blob.strip_prefix(MAGIC).ok_or(BadWeights("wrong file type"))?);
        if r.u32()? != VERSION as usize {
            return Err(BadWeights("unsupported version"));
        }
        let (nf, c) = (r.u32()?, r.u32()?);
        if nf == 0 || nf > 1024 || c == 0 || c > 1024 {
            return Err(BadWeights("bad shape"));
        }
        let mut pulse = Vec::new();
        for (i, o, k, s, p) in [(2, 32, 9, 3, 3), (32, 48, 6, 4, 1), (48, 64, 5, 5, 0)] {
            pulse.push((r.conv(i, o, k, s, p, 1)?, r.norm(o)?));
        }
        let feat = r.conv(nf, 64, 1, 1, 0, 1)?;
        let join = r.conv(128, c, 1, 1, 0, 1)?;
        let mut blocks = Vec::new();
        for d in DILATIONS {
            blocks.push(r.block(c, d)?);
        }
        let net = Net { features: nf, pulse, feat, join, blocks, norm: r.norm(c)?, head: r.conv(c, OUTPUTS, 1, 1, 0, 1)? };
        if r.0.is_empty() { Ok(net) } else { Err(BadWeights("trailing bytes")) }
    }

    pub fn features(&self) -> usize {
        self.features
    }

    /// `pulse`: 2 channels × 60 samples per epoch. `feat`: `features()` channels × epochs.
    /// Returns per-epoch probabilities.
    pub fn probabilities(&self, pulse: Tensor, feat: &Tensor) -> Vec<[f32; OUTPUTS]> {
        let mut x = pulse;
        for (conv, norm) in &self.pulse {
            x = conv.run(&x);
            norm.run(&mut x);
            relu(&mut x);
        }
        let mut f = self.feat.run(feat);
        relu(&mut f);
        let mut z = self.join.run(&concat(x, &f));
        relu(&mut z);
        for b in &self.blocks {
            b.run(&mut z);
        }
        self.norm.run(&mut z);
        let o = self.head.run(&z);
        (0..o.len)
            .map(|t| {
                softmax::<OUTPUTS>(std::array::from_fn(|c| o.row(c)[t]))
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn half_floats_decode() {
        assert_eq!(half(0x3C00), 1.0);
        assert_eq!(half(0xC100), -2.5);
        assert_eq!(half(0x0001), 2f32.powi(-24));
        assert_eq!(half(0), 0.0);
    }

    #[test]
    fn a_strided_padded_convolution_matches_the_definition() {
        let conv = Conv { inp: 1, out: 1, k: 3, stride: 2, pad: 1, dil: 1, w: vec![1.0, 10.0, 100.0], b: vec![0.5] };
        let y = conv.run(&Tensor { ch: 1, len: 5, data: vec![1.0, 2.0, 3.0, 4.0, 5.0] });
        assert_eq!(y.data, vec![210.5, 432.5, 54.5]);
    }

    #[test]
    fn damaged_weights_are_refused() {
        assert!(Net::from_bytes(b"nope").is_err());
        assert!(Net::from_bytes(b"OSLP\x01\0\0\0\x23\0\0\0\x60\0\0\0").is_err());
    }
}
