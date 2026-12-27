//! Frame types and their JSON headers (§4–§8). Unknown keys are ignored. Fields are declared in alphabetical order, so the JSON is sorted.

use crate::clip::{ClipHeader, Current};
use crate::frame::Frame;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

macro_rules! headers {
    ($($(#[$doc:meta])* $name:ident { $($field:ident : $ty:ty),* $(,)? })*) => { $(
        $(#[$doc])* #[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
        #[serde(rename_all = "camelCase", default)]
        pub struct $name { $(pub $field: $ty),* }
    )* };
}

headers! {
    Hello { app_version: String, current: Option<Current>, device_name: String, features: Vec<String>, highest: u64, images: Vec<String>, mode: String,
            now: u64, os: String, protocol_version: u32, run: String, seq: u64 }
    /// The first two messages of a pairing carry the same description of the sender.
    PairStart { commit: String, devices: u32, headless: bool, how: String, name: String, net: Option<String>, os: String, v: u32 }
    PairNonce { devices: u32, headless: bool, name: String, net: Option<String>, nonce: String, os: String }
    PairReveal { nonce: String, proof: Option<String> }
    PairPending { proof: Option<String> }
    PairConfirm { net: Option<String> }
    Reason { reason: String }
    Id { id: String }
    Ack { device: String, id: String }
    At { id: String, offset: u64 }
    Ping { t: u64 }
    RequestLatest { any: bool, since: u64 }
    AskClip { command: String }
    Endpoint { host: String, kind: String, port: u16 }
    Peer { endpoints: Vec<Endpoint>, key: String, name: String, os: String, seen: u64 }
    Peers { peers: Vec<Peer> }
    NetSummary { count: u32, digest: String, net: String }
    NetState { nets: Vec<NetSummary> }
    NetStatement { sig: String }
    NetInvite { net: String }
    Empty {}
    FileOffer { id: String, mime: String, name: String, size: Option<u64> }
    FileEnd { id: String, sha256: String, size: u64 }
    FileCancel { id: String, reason: String }
    ErrorMessage { code: String, message: String }
}

macro_rules! messages {
    ($($code:literal $name:ident $header:ty $(, $payload:ident)?;)*) => {
        #[derive(Clone, Debug, PartialEq)]
        pub enum Message { $($name($header $(, messages!(@bytes $payload))?)),* }

        #[derive(Debug, PartialEq, Eq)]
        pub enum BadFrame { UnknownType(u8), Header(u8) }

        impl Message {
            pub fn encode(&self) -> Frame { match self { $(messages!(@bind $name h $($payload)?) => messages!(@frame $code h $($payload)?)),* } }
            pub fn decode(f: Frame) -> Result<Message, BadFrame> {
                match f.kind { $($code => Ok(messages!(@make $name f $code $($payload)?)),)* k => Err(BadFrame::UnknownType(k)) }
            }
        }
    };
    (@bytes $p:ident) => { Vec<u8> };
    (@bind $name:ident $h:ident) => { Message::$name($h) };
    (@bind $name:ident $h:ident $p:ident) => { Message::$name($h, $p) };
    (@frame $code:literal $h:ident) => { Frame { kind: $code, header: json($h), payload: vec![] } };
    (@frame $code:literal $h:ident $p:ident) => { Frame { kind: $code, header: json($h), payload: $p.clone() } };
    (@make $name:ident $f:ident $code:literal) => { Message::$name(parse(&$f.header).ok_or(BadFrame::Header($code))?) };
    (@make $name:ident $f:ident $code:literal $p:ident) => { Message::$name(parse(&$f.header).ok_or(BadFrame::Header($code))?, $f.payload) };
}

fn json(value: &impl Serialize) -> Vec<u8> { serde_json::to_vec(value).expect("headers serialize") }
fn parse<T: DeserializeOwned>(bytes: &[u8]) -> Option<T> { serde_json::from_slice(bytes).ok() }

messages! {
    0x01 Hello Hello;
    0x04 PairStart PairStart;
    0x05 PairNonce PairNonce;
    0x06 PairReveal PairReveal;
    0x07 PairPending PairPending;
    0x08 PairConfirm PairConfirm;
    0x09 PairAbort Reason;
    0x0A Bye Reason;
    0x10 Clip ClipHeader, payload;
    0x11 ClipChunk At, payload;
    0x12 Ack Ack;
    0x13 Want At;
    0x20 Ping Ping;
    0x21 Pong Ping;
    0x30 RequestLatest RequestLatest;
    0x32 AskClip AskClip;
    0x40 FileOffer FileOffer;
    0x41 FileAccept At;
    0x42 FileChunk At, payload;
    0x43 FileEnd FileEnd;
    0x44 FileProgress At;
    0x45 FileDone Id;
    0x46 FileCancel FileCancel;
    0x50 NetState NetState;
    0x51 NetStatement NetStatement, payload;
    0x52 NetDone Empty;
    0x53 Peers Peers;
    0x54 NetInvite NetInvite;
    0x7F Error ErrorMessage;
}

impl Message {
    pub fn error(code: &str, message: impl Into<String>) -> Message { Message::Error(ErrorMessage { code: code.into(), message: message.into() }) }
}
