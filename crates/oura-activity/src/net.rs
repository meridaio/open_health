//! The network: a per-epoch projection, a dilated residual stack, and a class layer.
//! Layers are the ones `oura-sleep` runs; the blob comes from `tools/activity_training/export.py`.

use oura_sleep::net::{softmax, BadWeights, Block, Conv, Norm, Reader, Tensor};

const MAGIC: &[u8; 4] = b"OACT";
const VERSION: usize = 1;
/// Network outputs, in training order.
pub const OUTPUTS: usize = 9;

pub struct Net {
    input: Conv,
    blocks: Vec<Block>,
    norm: Norm,
    head: Conv,
}

/// What the network makes of every epoch.
pub struct Reading {
    pub probabilities: Vec<[f32; OUTPUTS]>,
    /// The last hidden layer, `[width][epochs]`: how an epoch looks to the network,
    /// in finer detail than its class.
    pub hidden: Tensor,
}

impl Net {
    pub fn from_bytes(blob: &[u8]) -> Result<Self, BadWeights> {
        let mut r = Reader(blob.strip_prefix(MAGIC).ok_or(BadWeights("wrong file type"))?);
        if r.u32()? != VERSION {
            return Err(BadWeights("unsupported version"));
        }
        let (features, width, depth) = (r.u32()?, r.u32()?, r.u32()?);
        if features != crate::features::FEATURES || !(1..=512).contains(&width) || !(1..=64).contains(&depth) {
            return Err(BadWeights("bad shape"));
        }
        let dilations = (0..depth).map(|_| r.u32()).collect::<Result<Vec<_>, _>>()?;
        if dilations.iter().any(|d| !(1..=256).contains(d)) {
            return Err(BadWeights("bad shape"));
        }
        let input = r.conv(features, width, 1, 1, 0, 1)?;
        let blocks = dilations.into_iter().map(|d| r.block(width, d)).collect::<Result<_, _>>()?;
        let net = Net { input, blocks, norm: r.norm(width)?, head: r.conv(width, OUTPUTS, 1, 1, 0, 1)? };
        if r.0.is_empty() { Ok(net) } else { Err(BadWeights("trailing bytes")) }
    }

    pub fn read(&self, features: &Tensor) -> Reading {
        let mut hidden = self.input.run(features);
        self.blocks.iter().for_each(|b| b.run(&mut hidden));
        self.norm.run(&mut hidden);
        let out = self.head.run(&hidden);
        let probabilities = (0..out.len).map(|t| softmax(std::array::from_fn(|c| out.row(c)[t]))).collect();
        Reading { probabilities, hidden }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn damaged_weights_are_refused() {
        assert!(Net::from_bytes(b"nope").is_err());
        assert!(Net::from_bytes(b"OACT\x01\0\0\0\x10\0\0\0\x60\0\0\0\x0c\0\0\0").is_err());
        assert!(Net::from_bytes(b"OACT\x01\0\0\0\x10\0\0\0\xff\xff\xff\xff\x01\0\0\0\x01\0\0\0").is_err());
    }
}
