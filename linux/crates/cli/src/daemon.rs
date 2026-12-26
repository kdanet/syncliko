//! The service: one device, and the local socket others on this machine talk to it through.

use crate::api::{Answer, ClipInfo, DeviceInfo, Request, decode, encode};
use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;
use syncliko_net::{Clip, Config, Device, Event, FileState, Joining, Link, Mode, Node, PairError};
use syncliko_protocol::clip::ClipHeader;
use syncliko_protocol::crypto::{Key, b64};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::broadcast::{Receiver, error::RecvError};

pub struct Paths { pub state: PathBuf, pub socket: PathBuf, pub received: PathBuf }

fn home() -> PathBuf { std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| ".".into()) }
fn xdg(var: &str, or: &str) -> PathBuf { std::env::var_os(var).map(PathBuf::from).filter(|p| p.is_absolute()).unwrap_or_else(|| home().join(or)) }

impl Paths {
    pub fn new() -> Paths {
        let state = std::env::var_os("SYNCLIKO_HOME").map(PathBuf::from).unwrap_or_else(|| xdg("XDG_DATA_HOME", ".local/share").join("syncliko"));
        // Next to the state if there's no runtime folder. A folder of its own for tests and second instances.
        let runtime = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).filter(|p| p.is_dir() && std::env::var_os("SYNCLIKO_HOME").is_none());
        Paths { socket: runtime.unwrap_or_else(|| state.clone()).join("syncliko.sock"), state, received: downloads() }
    }
}

/// The user's folder for downloads, by whatever name their desktop gave it.
fn downloads() -> PathBuf {
    if let Some(p) = std::env::var_os("SYNCLIKO_RECEIVED") { return p.into() }
    let named = std::fs::read_to_string(xdg("XDG_CONFIG_HOME", ".config").join("user-dirs.dirs")).ok().and_then(|t| {
        let line = t.lines().find_map(|l| l.strip_prefix("XDG_DOWNLOAD_DIR="))?.trim().trim_matches('"').to_owned();
        Some(line.strip_prefix("$HOME/").map_or_else(|| PathBuf::from(&line), |r| home().join(r)))
    });
    named.filter(|p| p.is_dir() && *p != home()).unwrap_or_else(|| home().join("Downloads"))
}

pub struct Options { pub headless: bool, pub port: Option<u16>, pub name: Option<String>, pub discover: bool }

pub async fn start(paths: &Paths, options: Options) -> io::Result<(Node, UnixListener)> {
    std::fs::create_dir_all(&paths.state)?;
    if UnixStream::connect(&paths.socket).await.is_ok() { return Err(io::Error::new(io::ErrorKind::AddrInUse, "Syncliko is running already")) }
    let _ = std::fs::remove_file(&paths.socket);
    let node = Node::start(Config {
        folder: paths.state.clone(), name: options.name, os: std::env::consts::OS.into(), version: env!("CARGO_PKG_VERSION").into(), headless: options.headless, port: options.port,
        bind: None, discover: options.discover, received: paths.received.clone(),
    }).await?;
    // The folder is private already; so is the socket from its first moment.
    // SAFETY: umask has no memory effects; nothing else creates files at this point.
    let old = unsafe { umask(0o177) };
    let listener = UnixListener::bind(&paths.socket);
    unsafe { umask(old) };
    Ok((node, listener?))
}

unsafe extern "C" { fn umask(mask: u32) -> u32; }

pub async fn serve(node: Node, listener: UnixListener) {
    while let Ok((stream, _)) = listener.accept().await {
        let node = node.clone();
        tokio::spawn(async move { let _ = client(node, stream).await; });
    }
}

struct Peer { read: tokio::io::Lines<BufReader<tokio::net::unix::OwnedReadHalf>>, write: tokio::net::unix::OwnedWriteHalf }

impl Peer {
    async fn next(&mut self) -> io::Result<Option<Request>> {
        loop {
            let Some(line) = self.read.next_line().await? else { return Ok(None) };
            if line.trim().is_empty() { continue }
            match serde_json::from_str(&line) { Ok(r) => return Ok(Some(r)), Err(e) => self.say(&Answer::error("badRequest", e)).await? }
        }
    }
    async fn say(&mut self, a: &Answer) -> io::Result<()> { let mut line = serde_json::to_vec(a)?; line.push(b'\n'); self.write.write_all(&line).await }
}

fn info(d: &Device) -> DeviceInfo {
    let state = match d.link { _ if d.off => "off", Link::Connected { overlay: false } => "connected", Link::Connected { overlay: true } => "overlay", Link::Paused => "paused", Link::Away => "away" };
    DeviceInfo { key: d.key.to_string(), name: d.name.clone(), os: d.os.clone(), state: state.into(), limited: d.limited, added_by: d.added_by.clone(), seen: d.seen, on: !d.off, informed: d.informed, networks: d.nets.iter().map(b64).collect() }
}

fn clip_info(c: &Clip, from: String) -> ClipInfo {
    ClipInfo { id: c.header.id.clone(), kind: c.header.kind.clone(), mime: c.header.mime.clone(), secret: c.header.sensitive, copied_at: c.header.created_at, from, data: encode(&c.content) }
}

pub fn event(e: Event) -> Answer {
    match e {
        Event::Changed => Answer::Changed,
        Event::Compare { digits, name, os, devices, adds, limited } => Answer::Compare { digits, name, os, devices, adds, limited },
        Event::Paired { name } => Answer::Done { name },
        Event::PairingFailed(e) => Answer::error("pairing", e),
        Event::Joined { name, by } => Answer::Joined { name, by },
        Event::Removed { by } => Answer::Removed { by },
        Event::Clip { clip, from, apply } => Answer::Clip { clip: clip_info(&clip, from), apply },
        Event::Offered { clip, from } => Answer::Offered { clip: clip_info(&clip, from) },
        Event::Delivered { id, to } => Answer::Delivered { id, to },
        Event::Asked { key, name } => Answer::Asked { key: key.to_string(), name },
        Event::File(t) => {
            let (state, path, error) = match t.state { FileState::Waiting => ("waiting", None, None), FileState::Asking => ("asking", None, None), FileState::Moving => ("moving", None, None), FileState::Done(p) => ("done", p, None), FileState::Failed(e) => ("failed", None, Some(e)) };
            Answer::File { id: t.id, peer: t.peer.to_string(), name: t.name, size: t.size, bytes: t.bytes, sending: t.sending, state: state.into(), path, error }
        }
        Event::WrongClock { name, by } => Answer::Notice { message: format!("The clocks of this device and {name} are {} min apart. After a break an older copy may win.", by.abs() / 60_000) },
        Event::Cloned { name } => Answer::Notice { message: format!("Two machines use the key of {name}. Remove it and pair both again.") },
        Event::Error(message) => Answer::Notice { message },
    }
}

/// A device by its key, the beginning of it, or its name.
pub fn find<'a>(devices: impl Iterator<Item = &'a DeviceInfo>, wanted: &str) -> Result<&'a DeviceInfo, String> {
    let all: Vec<_> = devices.collect();
    if let Some(d) = all.iter().find(|d| d.key == wanted) { return Ok(d) }
    let low = wanted.to_lowercase();
    let exact: Vec<_> = all.iter().filter(|d| d.name.to_lowercase() == low).collect();
    let some: Vec<_> = if exact.is_empty() { all.iter().filter(|d| d.name.to_lowercase().contains(&low) || wanted.len() >= 4 && d.key.starts_with(wanted)).collect() } else { exact };
    match some[..] { [d] => Ok(d), [] => Err(format!("no device called “{wanted}”")), _ => Err(format!("several devices match “{wanted}”; use the key from `syncliko devices --json`")) }
}

async fn next(events: &mut Receiver<Event>) -> Option<Event> { loop { match events.recv().await { Ok(e) => return Some(e), Err(RecvError::Lagged(_)) => {} Err(RecvError::Closed) => return None } } }

async fn client(node: Node, stream: UnixStream) -> io::Result<()> {
    let (read, write) = stream.into_split();
    let mut peer = Peer { read: BufReader::new(read).lines(), write };
    while let Some(r) = peer.next().await? {
        let mut events = node.events();
        let resolve = async |wanted: &str| -> Result<Key, String> {
            if let Some(k) = Key::parse(wanted) { return Ok(k) }
            let s = node.status().await;
            let all: Vec<_> = s.devices.iter().chain(&s.orphans).map(info).collect();
            find(all.iter(), wanted).map(|d| Key::parse(&d.key).unwrap())
        };
        macro_rules! key { ($k:expr) => { match resolve(&$k).await { Ok(k) => k, Err(e) => { peer.say(&Answer::error("noDevice", e)).await?; continue } } } }
        let done = |r: Result<(), String>| match r { Ok(()) => Answer::Ok, Err(e) => Answer::error("refused", e) };
        let answer = match r {
            Request::Status => {
                let s = node.status().await;
                Answer::Status { key: node.key.to_string(), name: s.name, port: s.port, paused: s.paused, limited: s.limited, networks: s.nets.iter().map(b64).collect(), devices: s.devices.iter().map(info).collect(), orphans: s.orphans.iter().map(info).collect() }
            }
            Request::Pair { nearby, limited } => match node.open_pairing(nearby).await {
                Ok(i) => { peer.say(&Answer::Invite { url: if nearby { String::new() } else { i.url() } }).await?; follow(&node, &mut peer, &mut events, limited, Some(i.token)).await? }
                Err(e) => Answer::error("pairing", e),
            },
            Request::Join { invite, key, limited } => {
                match (invite, key.as_deref().and_then(Key::parse)) {
                    (Some(i), _) => node.join(Joining::Invite(i)),
                    (_, Some(k)) => node.join(Joining::Nearby(k)),
                    _ => { peer.say(&Answer::error("pairing", PairError::BadInvite)).await?; continue }
                }
                follow(&node, &mut peer, &mut events, limited, None).await?
            }
            Request::Answer { .. } => Answer::error("badRequest", "nothing to answer"),
            Request::Nearby => Answer::Nearby { devices: node.nearby().await.into_iter().map(|(k, n)| (k.to_string(), n)).collect() },
            Request::Remove { keys } => { let mut all = BTreeSet::new(); let mut bad = None; for k in keys { match resolve(&k).await { Ok(k) => { all.insert(k); } Err(e) => bad = Some(e) } } if let Some(e) = bad { Answer::error("noDevice", e) } else { done(node.remove(all).await) } }
            Request::Adopt { keys } => { let mut all = vec![]; let mut bad = None; for k in keys { match resolve(&k).await { Ok(k) => all.push(k), Err(e) => bad = Some(e) } } if let Some(e) = bad { Answer::error("noDevice", e) } else { done(node.adopt(all).await) } }
            Request::Leave => { let _ = node.leave().await; Answer::Ok }
            Request::StartOver => { node.start_over(); Answer::Ok }
            Request::Switch { key, on } => { let k = key!(key); node.switch(k, on); Answer::Ok }
            Request::Pause { on } => { node.set_mode(if on { Mode::Paused } else { Mode::Auto }); Answer::Ok }
            Request::Copy { data, mime, secret, to } => {
                let mut only = vec![];
                for t in to { only.push(key!(t)) }
                let Some(bytes) = decode(&data) else { peer.say(&Answer::error("badRequest", "data isn't base64")).await?; continue };
                let now = syncliko_net::sys::wall() as i64;
                let made = match mime.filter(|m| m.starts_with("image/")) {
                    Some(m) => Some((ClipHeader::new("image", &m, &bytes, node.key, secret, now), bytes)),
                    None => String::from_utf8(bytes).ok().map(|t| ClipHeader::text(&t, node.key, secret, now)),
                };
                match made {
                    None => Answer::error("notText", "this is neither text nor a PNG or JPEG image; use `syncliko send` for files"),
                    Some((_, b)) if b.len() as u64 > syncliko_protocol::MAX_CLIP => Answer::error("tooLarge", "more than 20 MB; use `syncliko send`"),
                    Some((h, b)) => Answer::Sent { devices: node.copy(h, b, only).await },
                }
            }
            Request::Paste { ask } => {
                let s = node.status().await;
                match node.current().await {
                    Some(c) if !ask && !s.limited => Answer::Clip { clip: clip_info(&c, name(&s, &c)), apply: false },
                    _ if node.ask().await => {
                        // On a limited device somebody has to tap "Give".
                        let wait = async { loop { match next(&mut events).await {
                            Some(Event::Clip { clip, from, .. }) => return Answer::Clip { clip: clip_info(&clip, from), apply: false },
                            Some(Event::Error(e)) => return Answer::error("declined", e), None => return Answer::error("stopped", "stopped"), _ => {}
                        } } };
                        tokio::time::timeout(Duration::from_secs(if s.limited { 60 } else { 10 }), wait).await.unwrap_or_else(|_| Answer::error("noAnswer", "nobody gave the clipboard"))
                    }
                    _ => Answer::error("nobody", "none of your devices is connected"),
                }
            }
            Request::Give { key, yes } => { let k = key!(key); node.give(k, yes); Answer::Ok }
            Request::Send { path, to } => { let k = key!(to); if path.is_file() { Answer::Transfer { id: node.send_file(k, path).await } } else { Answer::error("noFile", "no such file") } }
            Request::AllowFile { id } => { node.allow_file(id); Answer::Ok }
            Request::CancelFile { id } => { node.cancel_file(id); Answer::Ok }
            Request::Watch => { peer.say(&Answer::Ok).await?; while let Some(e) = next(&mut events).await { peer.say(&event(e)).await? } return Ok(()) }
        };
        peer.say(&answer).await?;
    }
    Ok(())
}

fn name(s: &syncliko_net::Status, c: &Clip) -> String { s.devices.iter().find(|d| d.key.to_string() == c.header.origin).map_or_else(|| s.name.clone(), |d| d.name.clone()) }

/// Passes on how a pairing goes, and the user's answer.
async fn follow(node: &Node, peer: &mut Peer, events: &mut Receiver<Event>, limited: Option<bool>, invite: Option<[u8; 16]>) -> io::Result<Answer> {
    loop {
        tokio::select! {
            e = next(events) => match e {
                Some(mut e @ Event::Compare { .. }) => {
                    // What it will be, not what it asked for: a full device gets everything, passwords included.
                    if let (Event::Compare { adds: true, limited: joins, .. }, Some(chosen)) = (&mut e, limited) { *joins = chosen }
                    peer.say(&event(e)).await?
                }
                Some(e @ (Event::Paired { .. } | Event::PairingFailed(_))) => return Ok(event(e)),
                Some(_) => {}
                None => return Ok(Answer::error("stopped", "stopped")),
            },
            r = peer.next() => match r? {
                Some(Request::Answer { yes }) => node.answer(yes, limited),
                // Whoever asked has gone, and its code with it.
                _ => { node.close_pairing(invite); return Err(io::ErrorKind::UnexpectedEof.into()) }
            },
        }
    }
}

pub fn remove_socket(path: &Path) { let _ = std::fs::remove_file(path); }
