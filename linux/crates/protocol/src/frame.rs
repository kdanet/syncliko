//! `[type u8][headerLength u32][payloadLength u32][header JSON][payload]`, big-endian, as in v1.

pub const PREFIX: usize = 9;
pub const MAX_HEADER: usize = 65_536;
pub const MAX_PAYLOAD: usize = 1_048_576;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame { pub kind: u8, pub header: Vec<u8>, pub payload: Vec<u8> }

#[derive(Debug, PartialEq, Eq)]
pub struct TooLarge;

impl std::fmt::Display for TooLarge {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("the frame is too large") }
}
impl std::error::Error for TooLarge {}

/// Header and payload length from the first nine bytes.
pub fn lengths(prefix: &[u8; PREFIX]) -> Result<(usize, usize), TooLarge> {
    let at = |i: usize| u32::from_be_bytes(prefix[i..i + 4].try_into().unwrap()) as usize;
    let (header, payload) = (at(1), at(5));
    if header > MAX_HEADER || payload > MAX_PAYLOAD { Err(TooLarge) } else { Ok((header, payload)) }
}

impl Frame {
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(PREFIX + self.header.len() + self.payload.len());
        out.push(self.kind);
        out.extend((self.header.len() as u32).to_be_bytes());
        out.extend((self.payload.len() as u32).to_be_bytes());
        out.extend(&self.header);
        out.extend(&self.payload);
        out
    }

    /// The first frame in `bytes` and its length, None if it isn't complete yet.
    pub fn decode(bytes: &[u8]) -> Result<Option<(Frame, usize)>, TooLarge> {
        let Some(prefix) = bytes.first_chunk::<PREFIX>() else { return Ok(None) };
        let (h, p) = lengths(prefix)?;
        let Some(rest) = bytes.get(PREFIX..PREFIX + h + p) else { return Ok(None) };
        Ok(Some((Frame { kind: bytes[0], header: rest[..h].to_vec(), payload: rest[h..].to_vec() }, PREFIX + h + p)))
    }
}
