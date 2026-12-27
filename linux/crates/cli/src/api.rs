//! The local API: JSON, one object per line, over a socket only its owner can open. The window and the command line use it alike.

use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use std::path::PathBuf;
use crate::recent::Entry;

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
    /// `here`: it lies on this clipboard already. Otherwise, without `to`, it's put there, too.
    Copy { data: String, #[serde(default)] mime: Option<String>, #[serde(default)] secret: bool, #[serde(default)] to: Vec<String>, #[serde(default)] here: bool },
    Paste { #[serde(default)] ask: bool },
    /// `minutes`: for so long it needn't ask again.
    Give { key: String, yes: bool, #[serde(default)] minutes: u64 },
    /// A folder goes as a zip.
    Send { path: PathBuf, to: String },
    AllowFile { id: String },
    CancelFile { id: String },
    /// Files on their way and the last ones that are through.
    Files,
    /// Takes them out of the list; without ids all that are through.
    ForgetFiles { #[serde(default)] ids: Vec<String> },
    /// What was copied lately, or what of it has these words.
    Recent { #[serde(default)] search: String },
    /// Copies it again: here, and on the others. With `paste` the keys for that are pressed in the program that has the keyboard.
    Pick { id: String, #[serde(default)] paste: bool },
    Pin { id: String, on: bool },
    /// Without ids: all that aren't pinned.
    Forget { #[serde(default)] ids: Vec<String> },
    Undo,
    /// Settings of Recent. `refused`: the desktop didn't give us the keys (says the agent).
    Keep { #[serde(default)] limit: Option<usize>, #[serde(default)] hides: Option<bool>, #[serde(default)] shortcut: Option<String>, #[serde(default)] refused: Option<bool> },
    /// Somebody works at this machine, so it doesn't join as a server.
    HasDesktop,
    /// Every event from now on. `desktop`: this is the agent of a desktop session, of which there can be only one.
    Watch { #[serde(default)] desktop: bool },
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceInfo { pub key: String, pub name: String, pub os: String, pub state: String, pub limited: bool, #[serde(skip_serializing_if = "Option::is_none")] pub added_by: Option<String>, pub seen: u64, pub on: bool, pub informed: bool, pub networks: Vec<String> }

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipInfo { pub id: String, pub kind: String, pub mime: String, pub secret: bool, pub copied_at: i64, pub from: String, /** base64 */ pub data: String }

/// State: preparing (a folder is being packed), waiting, asking, moving, done or failed. `path`: what is sent, or where the received file is.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileInfo { pub id: String, pub peer: String, #[serde(default)] pub peer_name: String, pub name: String, pub size: Option<u64>, pub bytes: u64, pub sending: bool, pub state: String, pub path: Option<PathBuf>, pub error: Option<String>, #[serde(default)] pub at: i64 }

/// `file` is where the content lies. `excerpt`: the words around what was looked for, if they aren't at the beginning.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RecentInfo { #[serde(flatten)] pub entry: Entry, pub file: PathBuf, #[serde(default, skip_serializing_if = "Option::is_none")] pub excerpt: Option<String> }

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "is", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Answer {
    Ok,
    Error { message: String, #[serde(default)] code: String },
    Status { key: String, name: String, port: u16, paused: bool, limited: bool, networks: Vec<String>, devices: Vec<DeviceInfo>, orphans: Vec<DeviceInfo>, /** The agent of a desktop session is there. */ #[serde(default)] desktop: bool },
    Invite { url: String },
    Compare { digits: String, name: String, os: String, devices: u32, adds: bool, limited: bool },
    Done { name: String },
    Nearby { devices: Vec<(String, String)> },
    Sent { devices: usize, #[serde(default)] id: String },
    Transfer { id: String },
    Clip { #[serde(flatten)] clip: ClipInfo, apply: bool },
    Files { files: Vec<FileInfo> },
    /// `removed`: how many `undo` would bring back. `alone`: without other devices nothing is kept.
    Recent { clips: Vec<RecentInfo>, limit: usize, hides: bool, shortcut: String, refused: bool, removed: usize, paused: bool, alone: bool },
    // Events only
    Changed,
    Offered { #[serde(flatten)] clip: ClipInfo },
    Asked { key: String, name: String },
    File { #[serde(flatten)] file: FileInfo },
    RecentChanged,
    /// For the agent: this belongs on the clipboard now.
    Put { #[serde(flatten)] clip: ClipInfo, paste: bool },
    /// A device won't give its clipboard.
    Refused { message: String },
    Joined { name: String, by: String },
    Removed { by: String },
    Delivered { id: String, to: String },
    Notice { message: String },
}

impl Answer { pub fn error(code: &str, message: impl ToString) -> Answer { Answer::Error { message: message.to_string(), code: code.into() } } }

pub fn encode(bytes: &[u8]) -> String { STANDARD.encode(bytes) }
pub fn decode(text: &str) -> Option<Vec<u8>> { STANDARD.decode(text).ok() }
