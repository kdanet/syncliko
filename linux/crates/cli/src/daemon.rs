//! The service: one device, and the local socket others on this machine talk to it through.

use crate::api::{Answer, ClipInfo, DeviceInfo, FileInfo, RecentInfo, Request, decode, encode};
use crate::recent::{self, Recent};
use crate::transfers::{Transfers, zip_folder};
use std::collections::BTreeSet;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use syncliko_net::{Clip, Config, Device, Event, FileState, Joining, Link, Mode, Node, PairError};
use syncliko_protocol::clip::ClipHeader;
use syncliko_protocol::crypto::{Key, b64};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::broadcast::{self, Receiver, error::RecvError};

pub struct Paths { pub state: PathBuf, pub socket: PathBuf, pub received: PathBuf }

fn home() -> PathBuf { std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| ".".into()) }
fn xdg(var: &str, or: &str) -> PathBuf { std::env::var_os(var).map(PathBuf::from).filter(|p| p.is_absolute()).unwrap_or_else(|| home().join(or)) }

impl Paths {
    pub fn new() -> Paths {
        let state = std::env::var_os("SYNCLIKO_HOME").map(PathBuf::from).unwrap_or_else(|| xdg("XDG_DATA_HOME", ".local/share").join("syncliko"));
        // Next to the state if there's no runtime folder. A folder of its own for tests and second instances. Whoever comes by `su` or cron has the folder
        // without the variable.
        // SAFETY: only reads the user's number.
        let runtime = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).or_else(|| Some(PathBuf::from(format!("/run/user/{}", unsafe { getuid() })))).filter(|p| p.is_dir() && std::env::var_os("SYNCLIKO_HOME").is_none());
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
    // Two of them with one key would throw each other out, wherever their sockets are. Held until the process ends.
    let lock = std::fs::OpenOptions::new().create(true).append(true).open(paths.state.join("lock"))?;
    if lock.try_lock().is_err() { return Err(io::Error::new(io::ErrorKind::AddrInUse, "Syncliko is running already")) }
    std::mem::forget(lock);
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

unsafe extern "C" { fn umask(mask: u32) -> u32; fn getuid() -> u32; }

/// What the service adds to the node: Recent, the list of files, and whoever watches. `server`: it was told to be one.
pub struct Hub { node: Node, server: bool, recent: Mutex<Recent>, files: Mutex<Transfers>, out: broadcast::Sender<Answer>, /** The agent is there. */ desktop: AtomicBool, refused: AtomicBool }

pub async fn serve(node: Node, listener: UnixListener, state: &Path, server: bool) {
    let hub = Arc::new(Hub { server, recent: Mutex::new(Recent::open(state)), files: Mutex::new(Transfers::open(state)), out: broadcast::channel(1024).0, desktop: AtomicBool::new(false), refused: AtomicBool::new(false), node });
    tokio::spawn(hub.clone().pump(hub.node.events()));
    while let Ok((stream, _)) = listener.accept().await {
        let hub = hub.clone();
        tokio::spawn(async move { let _ = client(hub, stream).await; });
    }
}

fn now() -> i64 { syncliko_net::sys::wall() as i64 }

impl Hub {
    fn recent(&self) -> MutexGuard<'_, Recent> { self.recent.lock().unwrap() }
    fn files(&self) -> MutexGuard<'_, Transfers> { self.files.lock().unwrap() }
    fn tell(&self, a: Answer) { let _ = self.out.send(a); }

    /// Everything that happens goes through here, to be remembered and passed on.
    async fn pump(self: Arc<Self>, mut events: Receiver<Event>) {
        while let Some(e) = next(&mut events).await {
            match e {
                Event::Clip { ref clip, ref from, .. } => { let from = from.clone(); self.keep(clip, false, Some(from)); self.tell(event(e)) }
                Event::File(t) => self.report(file(t)).await,
                e => self.tell(event(e)),
            }
        }
    }

    /// Only for somebody who can look at it: on a server it would only lie around.
    fn keep(&self, c: &Clip, sent: bool, peer: Option<String>) {
        if !self.desktop.load(Ordering::Relaxed) { return }
        if let Err(e) = self.recent().add(&c.header.kind, &c.header.mime, c.header.sensitive, &c.content, now(), sent, peer) { eprintln!("Recent: {e}") }
        self.tell(Answer::RecentChanged);
    }

    async fn report(&self, mut f: FileInfo) {
        if f.peer_name.is_empty() { let s = self.node.status().await; f.peer_name = s.devices.iter().find(|d| d.key.to_string() == f.peer).map(|d| d.name.clone()).unwrap_or_default() }
        let told = self.files().update(f);
        if let Some(file) = told { self.tell(Answer::File { file }) }
    }

    /// A copy made here, on its way to the others. Returns to how many it went.
    async fn copy(&self, h: ClipHeader, content: Vec<u8>, only: Vec<Key>) -> usize {
        let s = self.node.status().await;
        let clip = Clip { header: h, content: Arc::new(content) };
        let sent = self.node.copy(clip.header.clone(), clip.content.to_vec(), only.clone()).await;
        if s.paused || s.limited || s.devices.is_empty() || !only.is_empty() && sent == 0 { return sent }
        let to: Vec<String> = s.devices.iter().filter(|d| !d.off && matches!(d.link, Link::Connected { .. }) && if only.is_empty() { !d.limited } else { only.contains(&d.key) }).map(|d| d.name.clone()).collect();
        self.keep(&clip, true, (sent > 0 && !to.is_empty()).then(|| to.join(", ")));
        sent
    }

    async fn send(self: &Arc<Self>, to: Key, path: PathBuf) -> String {
        if !path.is_dir() { return self.node.send_file(to, path).await }
        let id = syncliko_net::new_id();
        let name = path.file_name().map_or_else(|| "folder".into(), |n| n.to_string_lossy().into_owned());
        let (zip, stop) = self.files().pack(&id, &name);
        let f = FileInfo { id: id.clone(), peer: to.to_string(), peer_name: String::new(), name: format!("{name}.zip"), size: None, bytes: 0, sending: true, state: "preparing".into(), path: Some(path.clone()), error: None, at: now() };
        self.report(f.clone()).await;
        let (hub, zipped) = (self.clone(), zip.clone());
        tokio::spawn(async move {
            let r = tokio::task::spawn_blocking(move || zip_folder(&path, &zip, &stop)).await.unwrap_or_else(|e| Err(io::Error::other(e)));
            let goes = hub.files().packed(&f.id, &zipped);
            match r {
                Ok(()) if goes => hub.node.send_file_as(to, zipped, f.id).await,
                r => {
                    // Not to be taken for the file itself, which would delete the zip of a transfer that goes on.
                    let why = match r { Err(e) if e.kind() == io::ErrorKind::StorageFull => "noSpace", Err(_) if goes => "notZipped", _ => "cancelled" };
                    hub.report(FileInfo { state: "failed".into(), error: Some(why.into()), ..f }).await
                }
            }
        });
        id
    }

    async fn list(&self, words: String) -> Answer {
        let (clips, r, removed) = { let r = self.recent(); (r.list().into_iter().map(|e| { let f = r.file(&e); (e, f) }).collect::<Vec<_>>(), r.settings.clone(), r.removed()) };
        let hides = r.hides;
        let files: std::collections::HashMap<String, PathBuf> = clips.iter().map(|(e, f)| (e.id.clone(), f.clone())).collect();
        // Looking through long texts takes a while.
        let found = tokio::task::spawn_blocking(move || recent::search(clips, &words, hides)).await.unwrap_or_default();
        let s = self.node.status().await;
        let clips = found.into_iter().map(|(mut entry, excerpt)| { if hides && entry.secret { entry.preview.clear() } RecentInfo { file: files[&entry.id].clone(), entry, excerpt } }).collect();
        Answer::Recent { clips, limit: r.limit, hides, shortcut: r.shortcut, refused: self.refused.load(Ordering::Relaxed), removed, paused: s.paused, alone: s.devices.is_empty() }
    }

    /// Something was removed, and for a while it can be brought back.
    fn changed(self: &Arc<Self>, r: io::Result<()>) -> Answer {
        self.tell(Answer::RecentChanged);
        if self.recent().removed() > 0 {
            let hub = self.clone();
            tokio::spawn(async move { tokio::time::sleep(recent::UNDO + Duration::from_millis(100)).await; let gone = hub.recent().expire(); if gone { hub.tell(Answer::RecentChanged) } });
        }
        match r { Ok(()) => Answer::Ok, Err(e) => Answer::error("disk", e) }
    }
}

/// The agent is there for as long as its connection.
struct Agent<'a>(&'a Hub);
impl Drop for Agent<'_> { fn drop(&mut self) { self.0.desktop.store(false, Ordering::Relaxed); self.0.tell(Answer::Changed) } }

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
        Event::Refused(message) => Answer::Refused { message },
        Event::File(t) => Answer::File { file: file(t) },
        Event::WrongClock { name, by } => Answer::Notice { message: format!("The clocks of this device and {name} are {} min apart. After a break an older copy may win.", by.abs() / 60_000) },
        Event::Cloned { name } => Answer::Notice { message: format!("Two machines use the key of {name}. Remove it and pair both again.") },
        Event::Error(message) => Answer::Notice { message },
    }
}

fn file(t: syncliko_net::Transfer) -> FileInfo {
            let (state, path, error) = match t.state { FileState::Waiting => ("waiting", None, None), FileState::Asking => ("asking", None, None), FileState::Moving => ("moving", None, None), FileState::Done(p) => ("done", p, None), FileState::Failed(e) => ("failed", None, Some(e)) };
            FileInfo { id: t.id, peer: t.peer.to_string(), peer_name: String::new(), name: t.name, size: t.size, bytes: t.bytes, sending: t.sending, state: state.into(), path: path.or(t.source), error, at: now() }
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

async fn next<T: Clone>(events: &mut Receiver<T>) -> Option<T> { loop { match events.recv().await { Ok(e) => return Some(e), Err(RecvError::Lagged(_)) => {} Err(RecvError::Closed) => return None } } }

async fn client(hub: Arc<Hub>, stream: UnixStream) -> io::Result<()> {
    let node = &hub.node;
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
                Answer::Status { key: node.key.to_string(), name: s.name, port: s.port, paused: s.paused, limited: s.limited, networks: s.nets.iter().map(b64).collect(), devices: s.devices.iter().map(info).collect(), orphans: s.orphans.iter().map(info).collect(), desktop: hub.desktop.load(Ordering::Relaxed) }
            }
            Request::Pair { nearby, limited } => match node.open_pairing(nearby).await {
                Ok(i) => { peer.say(&Answer::Invite { url: if nearby { String::new() } else { i.url() } }).await?; follow(node, &mut peer, &mut events, limited, Some(i.token)).await? }
                Err(e) => Answer::error("pairing", e),
            },
            Request::Join { invite, key, limited } => {
                match (invite, key.as_deref().and_then(Key::parse)) {
                    (Some(i), _) => node.join(Joining::Invite(i)),
                    (_, Some(k)) => node.join(Joining::Nearby(k)),
                    _ => { peer.say(&Answer::error("pairing", PairError::BadInvite)).await?; continue }
                }
                follow(node, &mut peer, &mut events, limited, None).await?
            }
            Request::Answer { .. } => Answer::error("badRequest", "nothing to answer"),
            Request::Nearby => Answer::Nearby { devices: node.nearby().await.into_iter().map(|(k, n)| (k.to_string(), n)).collect() },
            Request::Remove { keys } => { let mut all = BTreeSet::new(); let mut bad = None; for k in keys { match resolve(&k).await { Ok(k) => { all.insert(k); } Err(e) => bad = Some(e) } } if let Some(e) = bad { Answer::error("noDevice", e) } else { done(node.remove(all).await) } }
            Request::Adopt { keys } => { let mut all = vec![]; let mut bad = None; for k in keys { match resolve(&k).await { Ok(k) => all.push(k), Err(e) => bad = Some(e) } } if let Some(e) = bad { Answer::error("noDevice", e) } else { done(node.adopt(all).await) } }
            Request::Leave => done(node.leave().await),
            Request::StartOver => { node.start_over(); Answer::Ok }
            Request::Switch { key, on } => { let k = key!(key); node.switch(k, on); Answer::Ok }
            Request::Pause { on } => { node.set_mode(if on { Mode::Paused } else { Mode::Auto }); Answer::Ok }
            Request::Copy { data, mime, secret, to, here } => {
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
                    Some((h, b)) => {
                        if only.is_empty() && !here { hub.tell(Answer::Put { clip: clip_info(&Clip { header: h.clone(), content: Arc::new(b.clone()) }, s_name(node).await), paste: false }) }
                        let id = h.id.clone();
                        Answer::Sent { devices: hub.copy(h, b, only).await, id }
                    }
                }
            }
            Request::Paste { ask } => {
                let s = node.status().await;
                match node.current().await {
                    Some(c) if !ask && !s.limited => Answer::Clip { clip: clip_info(&c, name(&s, &c)), apply: false },
                    _ => match node.ask().await {
                        0 => Answer::error("nobody", "none of your devices is connected"),
                        // On a limited device somebody has to tap "Give".
                        mut asked => {
                            let wait = async { loop { match next(&mut events).await {
                                Some(Event::Clip { clip, from, .. }) => return Answer::Clip { clip: clip_info(&clip, from), apply: false },
                                // One of them may have nothing while another one does.
                                Some(Event::Refused(e)) => { asked -= 1; if asked == 0 { return Answer::error("declined", e) } }
                                None => return Answer::error("stopped", "stopped"), _ => {}
                            } } };
                            tokio::time::timeout(Duration::from_secs(if s.limited { 60 } else { 10 }), wait).await.unwrap_or_else(|_| Answer::error("noAnswer", "nobody gave the clipboard"))
                        }
                    },
                }
            }
            Request::Give { key, yes, minutes } => { let k = key!(key); node.give(k, yes, minutes.min(24 * 60)); Answer::Ok }
            Request::Send { path, to } => { let k = key!(to); if path.is_file() || path.is_dir() { Answer::Transfer { id: hub.send(k, path).await } } else { Answer::error("noFile", "no such file") } }
            Request::AllowFile { id } => { node.allow_file(id); Answer::Ok }
            Request::CancelFile { id } => { let packing = hub.files().stop_packing(&id); if !packing { node.cancel_file(id) } Answer::Ok }
            Request::Files => Answer::Files { files: hub.files().list() },
            Request::ForgetFiles { ids } => { hub.files().forget(&ids); hub.tell(Answer::Changed); Answer::Ok }
            Request::Recent { search } => hub.list(search).await,
            Request::Pick { id, paste } => {
                let found = hub.recent().read(&id);
                match found {
                    None => Answer::error("gone", "it isn't in Recent any more"),
                    Some((e, content)) => {
                        let h = ClipHeader::new(&e.kind, &e.mime, &content, node.key, e.secret, now());
                        hub.tell(Answer::Put { clip: clip_info(&Clip { header: h.clone(), content: Arc::new(content.clone()) }, s_name(node).await), paste });
                        hub.copy(h, content, vec![]).await;
                        Answer::Ok
                    }
                }
            }
            Request::Pin { id, on } => { let r = hub.recent().pin(&id, on); hub.changed(r) }
            Request::Forget { ids } => { let r = hub.recent().forget(&ids); hub.changed(r) }
            Request::Undo => { let r = hub.recent().undo(); hub.changed(r) }
            Request::Keep { limit, hides, shortcut, refused } => {
                if let Some(r) = refused { hub.refused.store(r, Ordering::Relaxed) }
                let r = if limit.is_some() || hides.is_some() || shortcut.is_some() { hub.recent().change(limit, hides, shortcut) } else { Ok(()) };
                hub.changed(r)
            }
            Request::HasDesktop => { if !hub.server { node.has_desktop() } Answer::Ok }
            Request::Watch { desktop } => {
                let mut all = hub.out.subscribe();
                let _agent = if desktop {
                    if hub.desktop.swap(true, Ordering::Relaxed) { peer.say(&Answer::error("agent", "another agent is there already")).await?; continue }
                    if !hub.server { node.has_desktop() }
                    hub.tell(Answer::Changed);
                    Some(Agent(&hub))
                } else { None };
                peer.say(&Answer::Ok).await?;
                loop {
                    tokio::select! {
                        e = next(&mut all) => match e { Some(e) => peer.say(&e).await?, None => return Ok(()) },
                        // Whatever it says now, or that it's gone, ends this.
                        _ = peer.read.next_line() => return Ok(()),
                    }
                }
            }
        };
        peer.say(&answer).await?;
    }
    Ok(())
}

async fn s_name(node: &Node) -> String { node.status().await.name }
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
