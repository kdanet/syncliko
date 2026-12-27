//! Syncliko protocol v2 without any I/O: frames, messages, the statements that make up a network, pairing and the order of clips.
//! The specification is docs/network/protocol-draft.md; shared vectors are in protocol/network-vectors.json.

pub mod clip;
pub mod crypto;
pub mod frame;
pub mod messages;
pub mod network;
pub mod pairing;
pub mod statement;

pub const VERSION: u32 = 2;
pub const ALPN: &[u8] = b"syncliko/2";
pub const DEFAULT_PORT: u16 = 47833;
pub const SERVICE: &str = "_syncliko-net._tcp";
pub const CHUNK: usize = 262_144;
pub const MAX_CLIP: u64 = 20 * 1_048_576;
/// A copy is delivered while it is younger than this, over all hops together.
pub const FRESH_MS: u64 = 120_000;
