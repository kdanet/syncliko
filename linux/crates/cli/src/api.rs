//! The local API: JSON, one object per line, over a socket only its owner can open. The window and the command line use it alike.

use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Debug, Serialize, Deserialize)]
#[serde(tag = "do", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Request {
    Status,
    /// Opens a pairing window and follows the pairing: `invite`, `compare`, then `done` or `error`.
    Pair { #[serde(default)] nearby: bool, #[serde(default)] limited: Option<bool> },
    /// Joins with an invite, or a device from `nearby` by its key.
    Join { #[serde(default)] invite: Option<String>, #[serde(default)] key: Option<String>, #[serde(default)] limited: Option<bool> },
    /// The answer to `compare`, on the same connection.
    Answer { yes: bool },
    Nearby,
    Remove { keys: Vec<String> },
    /// "These are mine": devices that dropped out with the one that had added them.
    Adopt { keys: Vec<String> },
    Leave,
    StartOver,
    Switch { key: String, on: bool },
    Pause { on: bool },
    Copy { data: String, #[serde(default)] mime: Option<String>, #[serde(default)] secret: bool, #[serde(default)] to: Vec<String> },
    Paste { #[serde(default)] ask: bool },
    Give { key: String, yes: bool },
    Send { path: PathBuf, to: String },
    AllowFile { id: String },
    CancelFile { id: String },
    /// Every event from now on.
    Watch,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo { pub key: String, pub name: String, pub os: String, pub state: String, pub limited: bool, #[serde(skip_serializing_if = "Option::is_none")] pub added_by: Option<String>, pub seen: u64, pub on: bool, pub informed: bool, pub networks: Vec<String> }

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipInfo { pub id: String, pub kind: String, pub mime: String, pub secret: bool, pub copied_at: i64, pub from: String, /** base64 */ pub data: String }

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "is", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Answer {
    Ok,
    Error { message: String, #[serde(default)] code: String },
    Status { key: String, name: String, port: u16, paused: bool, limited: bool, networks: Vec<String>, devices: Vec<DeviceInfo>, orphans: Vec<DeviceInfo> },
    Invite { url: String },
    Compare { digits: String, name: String, os: String, devices: u32, adds: bool, limited: bool },
    Done { name: String },
    Nearby { devices: Vec<(String, String)> },
    Sent { devices: usize },
    Transfer { id: String },
    Clip { #[serde(flatten)] clip: ClipInfo, apply: bool },
    // Events only
    Changed,
    Offered { #[serde(flatten)] clip: ClipInfo },
    Asked { key: String, name: String },
    File { id: String, peer: String, name: String, size: Option<u64>, bytes: u64, sending: bool, state: String, path: Option<PathBuf>, error: Option<String> },
    Joined { name: String, by: String },
    Removed { by: String },
    Delivered { id: String, to: String },
    Notice { message: String },
}

impl Answer { pub fn error(code: &str, message: impl ToString) -> Answer { Answer::Error { message: message.to_string(), code: code.into() } } }

pub fn encode(bytes: &[u8]) -> String { STANDARD.encode(bytes) }
pub fn decode(text: &str) -> Option<Vec<u8>> { STANDARD.decode(text).ok() }
