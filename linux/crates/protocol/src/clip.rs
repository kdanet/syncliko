//! Clips and their order (§7).

use crate::crypto::{Key, b64, random, sha256};
use serde::{Deserialize, Serialize};

/// Greater values are a protocol error: beyond 2^53 JSON parsers disagree.
pub const MAX_STAMP: u64 = 1 << 52;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipHeader {
    /// ms since copying, set when the frame is written.
    pub age: u64,
    pub created_at: i64,
    pub id: String,
    /// `text`, `url` or `image`.
    pub kind: String,
    pub mime: String,
    pub net: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub only: Option<Vec<String>>,
    pub origin: String,
    pub sensitive: bool,
    pub sha256: String,
    pub size: u64,
    pub stamp: u64,
    /// Who has it, gets it directly or shouldn't get it: first characters of their keys.
    #[serde(default)]
    pub to: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Current { pub age: u64, pub id: String, pub origin: String, pub stamp: u64 }

pub fn hex(bytes: &[u8]) -> String { bytes.iter().map(|b| format!("{b:02x}")).collect() }

/// Text as it travels: LF line ends.
pub fn wire_text(text: &str) -> String { if text.contains('\r') { text.replace("\r\n", "\n").replace('\r', "\n") } else { text.to_owned() } }

/// For recognising our own clip when another clipboard bridge brings it back slightly changed.
pub fn echo_hash(kind: &str, content: &[u8]) -> [u8; 32] {
    match std::str::from_utf8(content) {
        Ok(t) if kind != "image" => sha256(&[wire_text(t).trim_end_matches('\n').as_bytes()]),
        _ => sha256(&[content]),
    }
}

/// True if the trimmed text is a single web link; the same rule on every platform.
pub fn is_link(text: &str) -> bool {
    if text.len() > 32_768 || text.encode_utf16().count() > 8_192 { return false }
    let t = text.trim();
    let lower = t.get(..8).unwrap_or(t).to_ascii_lowercase();
    let Some(rest) = (if lower.starts_with("https://") { t.get(8..) } else if lower.starts_with("http://") { t.get(7..) } else { None }) else { return false };
    if rest.contains(char::is_whitespace) { return false }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit('@').next().unwrap_or("").split(':').next().unwrap_or("");
    !host.is_empty()
}

impl ClipHeader {
    pub fn new(kind: &str, mime: &str, content: &[u8], origin: Key, sensitive: bool, created_at: i64) -> ClipHeader {
        ClipHeader {
            age: 0, created_at, id: b64(random::<16>()), kind: kind.into(), mime: mime.into(), net: String::new(), only: None, origin: origin.to_string(),
            sensitive, sha256: hex(&sha256(&[content])), size: content.len() as u64, stamp: 0, to: vec![],
        }
    }

    pub fn text(text: &str, origin: Key, sensitive: bool, created_at: i64) -> (ClipHeader, Vec<u8>) {
        let content = wire_text(text).into_bytes();
        let (kind, mime) = if is_link(text) { ("url", "text/uri-list") } else { ("text", "text/plain;charset=utf-8") };
        (Self::new(kind, mime, &content, origin, sensitive, created_at), content)
    }
}

/// Which copy is the current one. `running` is a clock in ms that doesn't stop while the device sleeps.
#[derive(Clone, Debug, Default)]
pub struct Order { pub highest: u64, current: Option<(u64, String, String, u64)> }

impl Order {
    /// A copy made here: its stamp is above every stamp seen before.
    pub fn copied(&mut self, id: &str, origin: &str, wall: u64, running: u64) -> u64 {
        self.highest = wall.max(self.highest + 1);
        self.current = Some((self.highest, origin.into(), id.into(), running));
        self.highest
    }

    /// Learnt from a header or a hello. False: out of range, a protocol error.
    pub fn learn(&mut self, stamp: u64) -> bool {
        if stamp > MAX_STAMP { return false }
        self.highest = self.highest.max(stamp);
        true
    }

    /// Whether a received clip goes on the clipboard; otherwise only to Recent.
    pub fn received(&mut self, stamp: u64, origin: &str, id: &str, age: u64, running: u64) -> bool {
        self.learn(stamp);
        if let Some((s, o, i, _)) = &self.current {
            if i == id || (stamp, origin) <= (*s, o.as_str()) { return false }
        }
        self.current = Some((stamp, origin.into(), id.into(), running.saturating_sub(age)));
        true
    }

    pub fn current(&self, running: u64) -> Option<Current> {
        self.current.as_ref().map(|(stamp, origin, id, at)| Current { age: running.saturating_sub(*at), id: id.clone(), origin: origin.clone(), stamp: *stamp })
    }

    /// The same clip came with a greater stamp: its holder raised it.
    pub fn raised(&mut self, id: &str, stamp: u64) {
        if let Some(c) = &mut self.current { if c.2 == id && c.0 < stamp && stamp <= MAX_STAMP { c.0 = stamp; self.highest = self.highest.max(stamp) } }
    }

    /// On a new connection: if our copy is the younger one but has the lower stamp, a clock is wrong and ours moves up.
    /// Returns the new stamp then. The other side does the same with the roles swapped.
    pub fn settle(&mut self, theirs: Option<&Current>, running: u64) -> Option<u64> {
        let (stamp, origin, id, at) = self.current.clone()?;
        let t = theirs?;
        let mine = running.saturating_sub(at);
        if t.id == id || mine + 1000 >= t.age || (stamp, &origin) >= (t.stamp, &t.origin) { return None }
        self.highest += 1;
        self.current = Some((self.highest, origin, id, at));
        Some(self.highest)
    }
}
