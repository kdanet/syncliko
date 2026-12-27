//! A device in its networks. One task owns all state; connections, dialling and files report to it.

use crate::conn::{self, ConnId, Incoming, Out, Wire};
use crate::discovery::{Discovery, Found, tag};
use crate::files::{FileState, Files, Transfer};
use crate::pair::{Card, Joining, PairError, Pairing};
use crate::store::Store;
use crate::sys;
use crate::tls::{Identity, Secured, Tls};
use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;
use syncliko_protocol::clip::{ClipHeader, Order, hex};
use syncliko_protocol::crypto::{Hash, Key, Signer, b64, random, sha256, unb64, unb64_32};
use syncliko_protocol::messages::*;
use syncliko_protocol::network::{Member, Network};
use syncliko_protocol::pairing::{How, Invite};
use syncliko_protocol::statement::{Role, Statement, clean_name};
use syncliko_protocol::{CHUNK, FRESH_MS, MAX_CLIP};
use tokio::net::TcpListener;
use tokio::sync::{broadcast, mpsc, oneshot};

#[derive(Clone, Debug)]
pub struct Config {
    /// Where the key and the networks are kept.
    pub folder: PathBuf,
    pub name: Option<String>,
    pub os: String,
    pub version: String,
    /// Joins as a limited device unless the other side chooses otherwise. See [`Node::has_desktop`].
    pub headless: bool,
    /// None: the usual port, or a free one.
    pub port: Option<u16>,
    pub bind: Option<IpAddr>,
    pub discover: bool,
    pub received: PathBuf,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mode { Auto, /** Copies come only when asked for. */ Ask, Paused }

impl Mode { fn name(self) -> &'static str { match self { Mode::Auto => "auto", Mode::Ask => "ask", Mode::Paused => "paused" } } }

#[derive(Clone, Debug)]
pub struct Clip { pub header: ClipHeader, pub content: Arc<Vec<u8>> }

impl Clip { pub fn text(&self) -> Option<&str> { if self.header.kind == "image" { None } else { std::str::from_utf8(&self.content).ok() } } }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Link { Connected { overlay: bool }, Paused, Away }

#[derive(Clone, Debug)]
pub struct Device { pub key: Key, pub name: String, pub os: String, pub limited: bool, pub added_by: Option<String>, pub link: Link, pub seen: u64, pub off: bool, pub nets: Vec<Hash>, /** Has compared statements since the last change. */ pub informed: bool }

#[derive(Clone, Debug, Default)]
pub struct Status { pub key: Option<Key>, pub name: String, pub port: u16, pub paused: bool, pub nets: Vec<Hash>, pub limited: bool, pub devices: Vec<Device>, /** Let in once, now out because the device that added them is. */ pub orphans: Vec<Device> }

#[derive(Clone, Debug)]
pub enum Event {
    /// Devices or their state changed.
    Changed,
    /// Compare `digits` with the other screen, then [`Node::answer`]. `devices` will share the clipboard, `limited` if it joins as such.
    Compare { digits: String, name: String, os: String, devices: u32, adds: bool, limited: bool },
    Paired { name: String },
    PairingFailed(PairError),
    /// Somebody else added a device to our network.
    Joined { name: String, by: String },
    /// This device was removed from a network.
    Removed { by: String },
    /// `apply`: it belongs on the clipboard; otherwise only in Recent.
    Clip { clip: Clip, from: String, apply: bool },
    /// From a limited device: show it, don't apply it.
    Offered { clip: Clip, from: String },
    Delivered { id: String, to: String },
    /// A limited device asks for the clipboard: [`Node::give`].
    Asked { key: Key, name: String },
    File(Transfer),
    /// A device won't give its clipboard, for this reason; see [`Node::ask`].
    Refused(String),
    /// A device's clock is off by this many ms.
    WrongClock { name: String, by: i64 },
    /// Two machines use the same key.
    Cloned { name: String },
    Error(String),
}

type Reply<T> = oneshot::Sender<T>;

enum Command {
    Status(Reply<Status>),
    OpenPairing { compare: bool, reply: Reply<Result<Invite, PairError>> },
    ClosePairing(Option<[u8; 16]>),
    Nearby(Reply<Vec<(Key, String)>>),
    Join(Joining),
    Answer { yes: bool, limited: Option<bool> },
    Adopt(Vec<Key>, Reply<Result<(), String>>),
    Remove(BTreeSet<Key>, Reply<Result<(), String>>),
    Leave(Reply<Result<(), String>>),
    StartOver,
    Switch(Key, bool),
    Mode(Mode),
    Copy { header: Box<ClipHeader>, content: Vec<u8>, only: Vec<Key>, reply: Reply<usize> },
    Current(Reply<Option<Clip>>),
    Ask(Reply<usize>),
    Give { key: Key, yes: bool, minutes: u64 },
    HasDesktop,
    SendFile(Key, PathBuf, Option<String>, Reply<String>),
    CancelFile(String),
    AllowFile(String),
    Bye(&'static str, Reply<()>),
    Wake,
}

/// A handle to a running device. Cheap to clone.
#[derive(Clone)]
pub struct Node { commands: mpsc::UnboundedSender<Command>, events: broadcast::Sender<Event>, pub key: Key, pub port: u16 }

macro_rules! ask { ($self:ident, |$reply:ident| $command:expr) => {{ let ($reply, answer) = oneshot::channel(); let _ = $self.commands.send($command); answer.await }} }

impl Node {
    pub async fn start(config: Config) -> io::Result<Node> {
        let (store, identity) = Store::open(&config.folder)?;
        let listener = listen(&config, store.port).await?;
        let port = listener.local_addr()?.port();
        let (commands, commands_rx) = mpsc::unbounded_channel();
        let (events, _) = broadcast::channel(1024);
        let node = Node { commands, events: events.clone(), key: identity.signer.key(), port };
        let state = State::new(config, store, identity, port, events)?;
        tokio::spawn(state.run(listener, commands_rx));
        Ok(node)
    }

    pub fn events(&self) -> broadcast::Receiver<Event> { self.events.subscribe() }
    pub async fn status(&self) -> Status { ask!(self, |reply| Command::Status(reply)).unwrap_or_default() }
    /// Opens a pairing window. With `compare` others find this device in their list; else they need the invite.
    pub async fn open_pairing(&self, compare: bool) -> Result<Invite, PairError> { ask!(self, |reply| Command::OpenPairing { compare, reply }).unwrap_or(Err(PairError::Lost)) }
    /// Closes the window of this invite, or, with None, gives up joining.
    pub fn close_pairing(&self, invite: Option<[u8; 16]>) { let _ = self.commands.send(Command::ClosePairing(invite)); }
    pub async fn nearby(&self) -> Vec<(Key, String)> { ask!(self, |reply| Command::Nearby(reply)).unwrap_or_default() }
    pub fn join(&self, whom: Joining) { let _ = self.commands.send(Command::Join(whom)); }
    /// The user compared the digits. `limited` overrides what the new device asked for.
    pub fn answer(&self, yes: bool, limited: Option<bool>) { let _ = self.commands.send(Command::Answer { yes, limited }); }
    pub async fn adopt(&self, keys: Vec<Key>) -> Result<(), String> { ask!(self, |reply| Command::Adopt(keys, reply)).unwrap_or(Err("stopped".into())) }
    pub async fn remove(&self, keys: BTreeSet<Key>) -> Result<(), String> { ask!(self, |reply| Command::Remove(keys, reply)).unwrap_or(Err("stopped".into())) }
    pub async fn leave(&self) -> Result<(), String> { ask!(self, |reply| Command::Leave(reply)).unwrap_or(Err("stopped".into())) }
    /// Forgets every network. The others have to be paired again.
    pub fn start_over(&self) { let _ = self.commands.send(Command::StartOver); }
    pub fn switch(&self, key: Key, on: bool) { let _ = self.commands.send(Command::Switch(key, on)); }
    pub fn set_mode(&self, mode: Mode) { let _ = self.commands.send(Command::Mode(mode)); }
    /// Sends a copy made here. With `only` it goes to these devices alone. Returns to how many it went.
    pub async fn copy(&self, header: ClipHeader, content: Vec<u8>, only: Vec<Key>) -> usize { ask!(self, |reply| Command::Copy { header: Box::new(header), content, only, reply }).unwrap_or(0) }
    pub async fn current(&self) -> Option<Clip> { ask!(self, |reply| Command::Current(reply)).ok().flatten() }
    /// Asks the others for the clipboard. Returns how many: each sends a clip or an [`Event::Refused`].
    pub async fn ask(&self) -> usize { ask!(self, |reply| Command::Ask(reply)).unwrap_or(0) }
    /// For so many `minutes` it needn't ask again; 0: only this once.
    pub fn give(&self, key: Key, yes: bool, minutes: u64) { let _ = self.commands.send(Command::Give { key, yes, minutes }); }
    /// Somebody works at this machine, which wasn't known at the start: a service may start before the desktop does.
    pub fn has_desktop(&self) { let _ = self.commands.send(Command::HasDesktop); }
    pub async fn send_file(&self, to: Key, path: PathBuf) -> String { ask!(self, |reply| Command::SendFile(to, path, None, reply)).unwrap_or_default() }
    /// The same under an id that is known before, from [`new_id`].
    pub async fn send_file_as(&self, to: Key, path: PathBuf, id: String) { let _ = ask!(self, |reply| Command::SendFile(to, path, Some(id), reply)); }
    pub fn cancel_file(&self, id: String) { let _ = self.commands.send(Command::CancelFile(id)); }
    pub fn allow_file(&self, id: String) { let _ = self.commands.send(Command::AllowFile(id)); }
    /// Says goodbye, so that nobody wakes this device by dialling it.
    pub async fn sleep(&self) { let _ = ask!(self, |reply| Command::Bye("sleep", reply)); }
    /// Says goodbye before the service stops. The others may call again.
    pub async fn quit(&self) { let _ = ask!(self, |reply| Command::Bye("quit", reply)); }
    /// The device woke up or its network changed.
    pub fn wake(&self) { let _ = self.commands.send(Command::Wake); }
}

async fn listen(config: &Config, saved: Option<u16>) -> io::Result<TcpListener> {
    let usual = [config.port, saved.filter(|_| config.port.is_none()), Some(syncliko_protocol::DEFAULT_PORT).filter(|_| config.port.is_none()), Some(0)];
    let mut last = io::Error::other("no port");
    for port in usual.into_iter().flatten() {
        let binds = config.bind.map_or(vec![IpAddr::V6(Ipv6Addr::UNSPECIFIED), IpAddr::V4(Ipv4Addr::UNSPECIFIED)], |b| vec![b]);
        for ip in binds { match TcpListener::bind(SocketAddr::new(ip, port)).await { Ok(l) => return Ok(l), Err(e) => last = e } }
    }
    Err(last)
}

#[derive(Default)]
struct Sync { sent: u8, got: u8, /** Networks of which only our proof went out so far. */ partial: Vec<Hash>, inbox: Vec<Statement>, size: usize, /** Digests as we sent them: news may come in before the answer does. */ digests: BTreeMap<Hash, Hash>, /** News from others meanwhile; goes out before our hello. */ late: Vec<Message> }

enum Phase { /** We answered the call and wait for the first frame. */ Called, Pairing(Box<Pairing>), /** We sent our summary, or are swapping statements. */ Syncing(Sync), /** Statements are equal; waiting for the other hello. */ Greeting, Up(Box<Hello>) }

struct Conn { wire: Wire, peer: Key, spki: Vec<u8>, dialled: bool, opened: u64, nets: Vec<Hash>, phase: Phase, overlay: bool, ping: u64, /** After waking: must answer a ping sent at this time. */ probe: u64, wants: Arc<tokio::sync::Semaphore> }

struct Window { how: How, token: Vec<u8>, until: u64, used: bool }

struct Held { clip: Clip, nets: Vec<Hash>, at: u64, own: bool }

struct Fetch { header: ClipHeader, stamp: u64, conn: ConnId, /** Others who announced it. */ others: Vec<ConnId>, data: Vec<u8>, at: u64, asked: u64 }

#[derive(Default)]
struct Dial { next: u64, wait: u64, busy: bool, /** It said goodbye. */ asleep: bool, /** Asleep, but worth one call, since we were, too. */ once: bool }

enum Inner { Accepted(io::Result<Secured>, SocketAddr), Dialled { whom: Whom, result: Result<(Secured, Endpoint), io::Error> } }

#[derive(Clone, Debug)]
enum Whom { Member(Key), Found(String, Vec<Hash>), Pair(Box<(How, Option<Vec<u8>>, Key)>, /** Which attempt. */ u64) }

struct State {
    config: Config, store: Store, identity: Identity, me: Key, tls: Arc<Tls>, port: u16, events: broadcast::Sender<Event>,
    run_id: String, seq: u64, mode: Mode, order: Order,
    conns: HashMap<ConnId, Conn>, next_conn: ConnId,
    frames: mpsc::Sender<(ConnId, Incoming)>, inner: mpsc::UnboundedSender<Inner>, frames_rx: Option<mpsc::Receiver<(ConnId, Incoming)>>, inner_rx: Option<mpsc::UnboundedReceiver<Inner>>,
    dials: HashMap<Key, Dial>, calls: BTreeMap<Key, VecDeque<(String, u64)>>,
    window: Option<Window>, pairing: Option<ConnId>, joining: bool, /** Counts attempts to join, so that the end of an old one means nothing to the next. */ attempt: u64, /** A network started for this pairing only. */ started: Option<Hash>,
    held: Option<Held>, /** What may still be asked for, and in which networks. */ kept: VecDeque<(Clip, Vec<Hash>)>, seen: VecDeque<String>, fetch: Option<Fetch>, /** Limited devices that asked for the clipboard, and when. */ asked: BTreeMap<Key, u64>, /** Those that needn't ask until then. */ given: BTreeMap<Key, u64>, /** Until when others may refuse what we asked for. */ asking_until: u64,
    files: HashMap<Key, Files>, reports: mpsc::UnboundedSender<Transfer>, reports_rx: Option<mpsc::UnboundedReceiver<Transfer>>,
    discovery: Option<Discovery>, found: HashMap<String, (Found, Option<Key>, u64)>, found_rx: Option<mpsc::UnboundedReceiver<Found>>, addresses: Vec<IpAddr>,
    /// Automatic copies wait until then: after a long absence the others may know of a removal.
    hold_until: u64, /** Who copied meanwhile learns then to how many it went. */ held_reply: Option<Reply<usize>>, last_contact: u64, informed: BTreeSet<Key>,
    /// We said goodbye and call nobody until then.
    quiet_until: u64,
    /// Calls that aren't through with TLS yet, the oldest first. Anybody can make them.
    handshakes: VecDeque<tokio::task::AbortHandle>,
}

const TICK: Duration = Duration::from_millis(500);
const MOST_HANDSHAKES: usize = 32;

/// Something another device says, for the user to read.
fn spoken(text: &str) -> String { text.chars().filter(|c| !c.is_control()).take(200).collect() }

fn endpoint(ip: IpAddr, port: u16) -> Endpoint { Endpoint { host: ip.to_string(), kind: if sys::is_overlay(ip) { "overlay" } else { "lan" }.into(), port } }

impl State {
    fn new(config: Config, store: Store, identity: Identity, port: u16, events: broadcast::Sender<Event>) -> io::Result<State> {
        let tls = Arc::new(Tls::new(&identity).map_err(io::Error::other)?);
        let (frames, frames_rx) = mpsc::channel(64);
        let (inner, inner_rx) = mpsc::unbounded_channel();
        let (reports, reports_rx) = mpsc::unbounded_channel();
        let (found, found_rx) = mpsc::unbounded_channel();
        let discovery = if config.discover { Discovery::start(port, found) } else { None };
        let mut order = Order::default();
        order.learn(store.highest);
        let mode = if store.paused { Mode::Paused } else { Mode::Auto };
        let mut s = State {
            me: identity.signer.key(), config, store, identity, tls, port, events, run_id: b64(random::<9>()), seq: 0, mode, order, conns: HashMap::new(), next_conn: 1,
            frames, inner, frames_rx: Some(frames_rx), inner_rx: Some(inner_rx), dials: HashMap::new(), calls: BTreeMap::new(), window: None, pairing: None, joining: false, attempt: 0, started: None,
            held: None, kept: VecDeque::new(), seen: VecDeque::new(), fetch: None, asked: BTreeMap::new(), given: BTreeMap::new(), asking_until: 0, files: HashMap::new(), reports, reports_rx: Some(reports_rx),
            discovery, found: HashMap::new(), found_rx: Some(found_rx), addresses: sys::addresses(), hold_until: 0, held_reply: None, last_contact: 0, informed: BTreeSet::new(), quiet_until: 0, handshakes: VecDeque::new(),
        };
        let last = s.store.known.values().map(|k| k.seen).max().unwrap_or(0);
        if last != 0 && sys::wall().saturating_sub(last) > 3_600_000 { s.hold_until = sys::running() + 3_000 }
        if s.store.port != Some(port) { s.store.port = Some(port); s.save() }
        s.announce();
        Ok(s)
    }

    async fn run(mut self, listener: TcpListener, mut commands: mpsc::UnboundedReceiver<Command>) {
        let (mut frames, mut inner, mut reports, mut found) = (self.frames_rx.take().unwrap(), self.inner_rx.take().unwrap(), self.reports_rx.take().unwrap(), self.found_rx.take().unwrap());
        let mut tick = tokio::time::interval(TICK);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut last_tick = sys::running();
        // Out of file descriptors, for example: the next tick tries again.
        let mut deaf = false;
        loop {
            tokio::select! {
                c = commands.recv() => match c { Some(c) => self.command(c), None => break },
                Some((id, i)) = frames.recv() => self.incoming(id, i),
                Some(i) = inner.recv() => self.inner(i),
                Some(t) = reports.recv() => self.reported(t),
                Some(f) = found.recv() => self.discovered(f),
                a = listener.accept(), if !deaf => if let Ok((tcp, from)) = a { self.accept(tcp, from) } else { deaf = true },
                _ = tick.tick() => {
                    deaf = false;
                    let now = sys::running();
                    // Nobody told us that we slept, but the clock did.
                    if now - last_tick > 30_000 { self.woke() }
                    last_tick = now;
                    self.tick(now);
                }
            }
        }
        for c in self.conns.values() { c.wire.send(Message::Bye(Reason { reason: "quit".into() })); c.wire.close() }
        if let Some(d) = &self.discovery { d.stop() }
    }

    fn emit(&self, e: Event) { let _ = self.events.send(e); }
    fn save(&mut self) { self.store.highest = self.order.highest; if let Err(e) = self.store.save() { self.emit(Event::Error(format!("can't save: {e}"))) } }
    fn net(&self, id: &Hash) -> Option<&Network> { self.store.networks.iter().find(|n| n.id == *id) }
    fn role(&self, net: &Hash, key: Key) -> Option<Role> { self.net(net).and_then(|n| n.view().role(key)) }
    /// Networks both we and `key` belong to.
    fn shared(&self, key: Key) -> Vec<Hash> {
        self.store.networks.iter().filter(|n| { let v = n.view(); v.role(self.me).is_some() && v.role(key).is_some() }).map(|n| n.id).collect()
    }
    fn members(&self) -> BTreeMap<Key, (Member, Vec<Hash>)> {
        let mut out: BTreeMap<Key, (Member, Vec<Hash>)> = BTreeMap::new();
        for n in &self.store.networks {
            let v = n.view();
            if v.role(self.me).is_none() { continue }
            for m in v.members.values() { let e = out.entry(m.key).or_insert_with(|| (m.clone(), vec![])); e.1.push(n.id); if m.role > e.0.role { e.0 = m.clone() } }
        }
        out
    }
    fn my_name(&self) -> String { clean_name(&self.store.name.clone().or_else(|| self.config.name.clone()).unwrap_or_else(sys::host_name)) }
    fn name_of(&self, key: Key) -> String {
        if key == self.me { return self.my_name() }
        if let Some(k) = self.store.known.get(&key).filter(|k| !k.name.is_empty()) { return k.name.clone() }
        self.store.networks.iter().flat_map(|n| n.statements()).find_map(|s| match &s.body {
            syncliko_protocol::statement::Body::Start { name, .. } | syncliko_protocol::statement::Body::Add { name, .. } if s.entry().is_some_and(|(k, _, _)| k == key) => Some(name.clone()),
            _ => None,
        }).unwrap_or_else(|| key.short())
    }
    fn promised(&self, key: Key) -> Option<Hash> { self.store.known.get(&key)?.promised.as_deref().and_then(unb64_32) }
    fn is_off(&self, key: Key) -> bool { self.store.known.get(&key).is_some_and(|k| k.off) }
    fn is_limited(&self, key: Key) -> bool { self.shared(key).iter().all(|n| self.role(n, key) != Some(Role::Full)) }
    fn up(&self, key: Key) -> Option<(ConnId, &Conn)> { self.conns.iter().find(|(_, c)| c.peer == key && matches!(c.phase, Phase::Up(_))).map(|(i, c)| (*i, c)) }
    fn announce(&self) {
        if let Some(d) = &self.discovery {
            let nets: Vec<Hash> = self.store.networks.iter().filter(|n| n.view().role(self.me).is_some()).map(|n| n.id).collect();
            let name = self.my_name();
            d.announce(&nets, self.window.as_ref().filter(|w| w.how == How::Compare && !w.used).map(|_| (name.as_str(), self.me.to_string())));
        }
    }

    // ---- commands

    fn command(&mut self, c: Command) {
        match c {
            Command::Status(r) => { let _ = r.send(self.status()); }
            Command::OpenPairing { compare, reply } => { let _ = reply.send(self.open_window(compare)); }
            Command::ClosePairing(invite) => {
                // Somebody who hangs up late must not close a window opened since.
                if invite.is_some_and(|t| self.window.as_ref().is_none_or(|w| w.token != t)) { return }
                let own = self.pairing.filter(|id| self.conns.get(id).is_some_and(|c| c.dialled == invite.is_none()));
                if invite.is_some() { self.window = None }
                if let Some(id) = own { self.pairing_failed(id, PairError::Declined, true) }
                else if invite.is_none() && self.joining {
                    self.attempt += 1;
                    match self.conns.iter().find(|(_, c)| c.dialled && matches!(c.phase, Phase::Pairing(_))).map(|(i, _)| *i) {
                        Some(id) => self.pairing_failed(id, PairError::Declined, true),
                        None => { self.joining = false; self.emit(Event::PairingFailed(PairError::Declined)) }
                    }
                }
                self.announce();
            }
            Command::Nearby(r) => { let _ = r.send(self.found.values().filter_map(|(f, _, _)| Some((Key::parse(f.key.as_ref()?)?, clean_name(f.pairing.as_ref()?)))).collect()); }
            Command::Join(j) => self.join(j),
            Command::Answer { yes, limited } => self.answered(yes, limited),
            Command::Adopt(keys, r) => { let _ = r.send(self.adopt(keys)); }
            Command::Remove(keys, r) => { let _ = r.send(self.remove(keys)); }
            Command::Leave(r) => { let me = BTreeSet::from([self.me]); let _ = r.send(self.remove(me)); }
            Command::StartOver => { self.store.networks.clear(); self.order = Order::default(); self.held = None; for k in self.store.known.values_mut() { k.promised = None } self.changed(); }
            Command::Switch(key, on) => { self.store.known.entry(key).or_default().off = !on; if !on { self.close_peer(key) } else { self.dials.remove(&key); } self.changed(); }
            Command::Mode(m) => { self.mode = m; self.store.paused = m == Mode::Paused; if self.store.paused { self.fetch = None } self.save(); self.greet_again(None); self.emit(Event::Changed); }
            Command::Copy { header, content, only, reply } => {
                let waits = only.is_empty() && self.mode != Mode::Paused && sys::running() < self.hold_until;
                let sent = self.copied(*header, content, only);
                if let Some(old) = self.held_reply.take() { let _ = old.send(0); }
                if waits { self.held_reply = Some(reply) } else { let _ = reply.send(sent); }
            }
            Command::Current(r) => { let _ = r.send(self.held.as_ref().map(|h| h.clip.clone())); }
            Command::Ask(r) => {
                let ids: Vec<ConnId> = self.conns.iter().filter(|(_, c)| matches!(c.phase, Phase::Up(_)) && !self.is_limited(c.peer)).map(|(i, _)| *i).collect();
                for id in &ids { self.conns[id].wire.send(Message::AskClip(AskClip::default())) }
                self.asking_until = sys::running() + 90_000;
                let _ = r.send(ids.len());
            }
            Command::Give { key, yes, minutes } => {
                if yes && minutes > 0 { self.given.insert(key, sys::running() + minutes * 60_000); } else if !yes { self.given.remove(&key); }
                self.give(key, yes)
            }
            Command::HasDesktop => self.config.headless = false,
            Command::SendFile(to, path, id, r) => { let _ = r.send(self.with_files(to, |f, w| f.send(path, id.unwrap_or_else(crate::files::new_id), w))); }
            Command::CancelFile(id) => for k in self.files.keys().copied().collect::<Vec<_>>() { self.with_files(k, |f, w| f.cancel(&id, w)); },
            Command::AllowFile(id) => for k in self.files.keys().copied().collect::<Vec<_>>() { self.with_files(k, |f, w| f.allow(&id, w)); },
            Command::Bye(reason, r) => {
                self.quiet_until = sys::running() + 60_000;
                for c in self.conns.values() { c.wire.send(Message::Bye(Reason { reason: reason.into() })); c.wire.close() }
                tokio::spawn(async move { tokio::time::sleep(Duration::from_millis(200)).await; let _ = r.send(()); });
            }
            Command::Wake => self.woke(),
        }
    }

    fn status(&self) -> Status {
        let device = |m: &Member, nets: Vec<Hash>| {
            let known = self.store.known.get(&m.key).cloned().unwrap_or_default();
            let link = match self.up(m.key) {
                Some((_, Conn { phase: Phase::Up(h), .. })) if h.mode == "paused" => Link::Paused,
                Some((_, c)) => Link::Connected { overlay: c.overlay },
                None => Link::Away,
            };
            Device {
                key: m.key, name: self.name_of(m.key), os: if known.os.is_empty() { m.os.clone() } else { known.os }, limited: m.role == Role::Limited,
                added_by: (m.added_by != m.key).then(|| self.name_of(m.added_by)), link, seen: known.seen, off: known.off, nets, informed: self.informed.contains(&m.key),
            }
        };
        let members = self.members();
        Status {
            key: Some(self.me), name: self.my_name(), port: self.port, paused: self.mode == Mode::Paused, nets: self.store.networks.iter().filter(|n| n.view().role(self.me).is_some()).map(|n| n.id).collect(),
            limited: members.get(&self.me).is_some_and(|(m, _)| m.role == Role::Limited),
            devices: members.values().filter(|(m, _)| m.key != self.me).map(|(m, n)| device(m, n.clone())).collect(),
            orphans: self.store.networks.iter().filter(|n| n.view().role(self.me).is_some()).flat_map(|n| n.view().orphans().into_iter().map(move |m| (m, n.id))).map(|(m, n)| device(&m, vec![n])).collect(),
        }
    }

    /// Something about the networks changed: save, tell, and cut off whoever is out.
    fn changed(&mut self) {
        self.save();
        self.informed.clear();
        for id in self.conns.keys().copied().collect::<Vec<_>>() {
            let Some(c) = self.conns.get(&id) else { continue };
            if !matches!(c.phase, Phase::Up(_) | Phase::Greeting) { continue }
            let shared = self.shared(c.peer);
            if shared.is_empty() || self.is_off(c.peer) {
                // Whoever is out is told why.
                for n in c.nets.clone() { if let Some(net) = self.net(&n) { for s in net.proof(self.me, c.peer) { c.wire.send(wrap(s)) } } }
                c.wire.send(Message::error("unauthorized", "not a member"));
                c.wire.close();
                self.closed(id, "not a member");
            } else {
                self.informed.insert(c.peer);
                self.conns.get_mut(&id).unwrap().nets = shared;
            }
        }
        let members: BTreeSet<Key> = self.members().into_keys().collect();
        for (_, mut f) in self.files.extract_if(|k, _| !members.contains(k)) { f.close() }
        self.given.retain(|k, _| members.contains(k));
        let known = &self.store.known;
        self.dials.retain(|k, _| members.contains(k) || known.get(k).is_some_and(|k| k.promised.is_some()));
        self.announce();
        self.emit(Event::Changed);
    }

    /// Passes statements on to everybody connected who may not have them.
    fn spread(&mut self, net: Hash, ids: &[Hash], except: Option<ConnId>) {
        if ids.is_empty() { return }
        let Some(n) = self.net(&net) else { return };
        let out: Vec<Message> = n.statements().filter(|s| ids.contains(&s.id)).map(wrap).collect();
        for (id, c) in &mut self.conns {
            if Some(*id) == except || !c.nets.contains(&net) { continue }
            match &mut c.phase {
                Phase::Up(_) | Phase::Greeting => for m in &out { c.wire.send(m.clone()) },
                Phase::Syncing(s) => s.late.extend(out.iter().cloned()),
                _ => {}
            }
        }
    }

    fn adopt(&mut self, keys: Vec<Key>) -> Result<(), String> {
        for key in keys {
            let Some(n) = self.store.networks.iter_mut().find(|n| n.view().orphans().iter().any(|m| m.key == key)) else { return Err("no such device".into()) };
            let (net, spki, m) = { let v = n.view(); (n.id, v.spki(key).unwrap_or_default().to_vec(), v.orphans().into_iter().find(|m| m.key == key).unwrap()) };
            let id = n.add(&self.identity.signer, &spki, m.role, &m.name, &m.os).map_err(|e| e.to_string())?;
            self.spread(net, &[id], None);
        }
        self.changed();
        Ok(())
    }

    fn remove(&mut self, keys: BTreeSet<Key>) -> Result<(), String> {
        let (mut done, mut problem) = (false, None);
        for i in 0..self.store.networks.len() {
            let mut n = self.store.networks[i].clone();
            // Whoever was put out by somebody else may still put out the thief who did it.
            let is_ours = { let v = n.view(); v.role(self.me).is_some() || v.removed_by(self.me).is_some_and(|by| by != self.me) };
            if !is_ours || !keys.iter().any(|k| n.view().role(*k).is_some()) { continue }
            match n.remove(&self.identity.signer, &keys) {
                Ok(_) if keys.iter().any(|k| n.view().role(*k).is_some()) => problem = Some("the device is still in; start a new network".to_owned()),
                Ok(id) => {
                    let net = n.id;
                    self.store.networks[i] = n;
                    self.spread(net, &[id], None);
                    done = true;
                }
                Err(e) => problem = Some(e.to_string()),
            }
        }
        if done { self.changed() }
        match problem { Some(p) => Err(p), None if done => Ok(()), None => Err("no such device".into()) }
    }

    fn switch_window(&mut self) { self.window = None; self.announce(); }

    // ---- pairing

    fn card(&self, peer: Key) -> Card {
        // The network we can add to: one we are full in.
        let net = self.store.networks.iter().find(|n| n.view().role(self.me) == Some(Role::Full));
        Card { name: self.my_name(), os: self.config.os.clone(), headless: self.config.headless, net: net.map(|n| n.id), /* one that is paired once more isn't counted twice */ devices: net.map_or(1, |n| n.view().members.keys().filter(|k| **k != peer).count() as u32) }
    }

    fn open_window(&mut self, compare: bool) -> Result<Invite, PairError> {
        if self.pairing.is_some() { return Err(PairError::Busy) }
        let invite = Invite::new(self.me, self.port, self.addresses.iter().map(|a| a.to_string()).take(6).collect());
        let (how, minutes) = if compare { (How::Compare, 2) } else { (How::Invite, 5) };
        self.window = Some(Window { how, token: invite.token.to_vec(), until: sys::running() + minutes * 60_000, used: false });
        self.announce();
        Ok(invite)
    }

    fn join(&mut self, whom: Joining) {
        if self.pairing.is_some() || self.joining { return self.emit(Event::PairingFailed(PairError::Busy)) }
        let (key, how, token, places) = match whom {
            Joining::Invite(text) => match Invite::parse(&text) {
                Some(i) if i.key != self.me => (i.key, How::Invite, Some(i.token.to_vec()), i.hosts.iter().map(|h| Endpoint { host: h.clone(), kind: "lan".into(), port: i.port }).collect::<Vec<_>>()),
                _ => return self.emit(Event::PairingFailed(PairError::BadInvite)),
            },
            Joining::Nearby(key) => match self.found.values().find(|(f, _, _)| f.key.as_deref() == Some(&key.to_string())) {
                Some((f, _, _)) => (key, How::Compare, None, f.addresses.iter().map(|a| endpoint(*a, f.port)).collect()),
                None => return self.emit(Event::PairingFailed(PairError::Unreachable)),
            },
        };
        self.joining = true;
        self.attempt += 1;
        self.dial(Whom::Pair(Box::new((how, token, key)), self.attempt), Some(key), places);
    }

    fn pairing_failed(&mut self, id: ConnId, why: PairError, tell: bool) {
        if self.pairing == Some(id) || self.conns.get(&id).is_some_and(|c| c.dialled) { self.emit(Event::PairingFailed(why)); }
        if self.pairing == Some(id) {
            self.pairing = None;
            if let Some(net) = self.started.take() { self.store.networks.retain(|n| n.id != net); self.save() }
            if self.window.as_ref().is_some_and(|w| w.used) { self.switch_window() }
        }
        // A stranger who fails here has nothing to do with our own attempt elsewhere.
        if self.conns.get(&id).is_some_and(|c| c.dialled) { self.joining = false }
        if let Some(c) = self.conns.remove(&id) { if tell { c.wire.send(Message::PairAbort(Reason { reason: why.code().into() })) } c.wire.close() }
    }

    fn pair_message(&mut self, id: ConnId, m: Message, raw: Vec<u8>) {
        let me = self.me;
        // An open window, and the first message.
        if let (Message::PairStart(s), Some(Phase::Called)) = (&m, self.conns.get(&id).map(|c| &c.phase)) {
            let now = sys::running();
            let Some((how, token)) = self.window.as_ref().filter(|w| !w.used && now < w.until).map(|w| (w.how, w.token.clone())) else { return self.pairing_failed(id, PairError::Expired, true) };
            if self.pairing.is_some() && how == How::Compare { return self.pairing_failed(id, PairError::Busy, true) }
            let card = self.card(self.conns[&id].peer);
            let c = self.conns.get_mut(&id).unwrap();
            match Pairing::answer(how, me, c.peer, (how == How::Invite).then_some(token), card, s, raw) {
                Ok((p, reply)) => { c.wire.send(reply); c.phase = Phase::Pairing(Box::new(p)); }
                Err(e) => self.pairing_failed(id, e, true),
            }
            return;
        }
        let Some(Conn { phase: Phase::Pairing(p), wire, .. }) = self.conns.get_mut(&id) else { return self.drop_conn(id, "unexpected pairing message") };
        // Only when the inviting side has asked its user does the joining one show the digits.
        let show = matches!(m, Message::PairReveal(_) | Message::PairPending(_));
        let step = match m {
            Message::PairNonce(n) => p.nonce(&n, raw).map(|r| wire.send(r)),
            Message::PairReveal(r) => p.reveal(&r).map(|r| wire.send(r)),
            Message::PairPending(x) => p.pending(&x),
            Message::PairAbort(r) => return self.pairing_failed(id, PairError::from_code(&r.reason), false),
            Message::PairConfirm(_) if p.is_ready() => { p.heard_yes = true; return self.try_finish(id) }
            _ => Err(PairError::Suspicious),
        };
        if let Err(e) = step { return self.pairing_failed(id, e, true) }
        let joiner = p.joiner;
        if !show { return }
        if let Some(other) = self.pairing.filter(|o| *o != id) {
            // Somebody else holds the same code: neither can be trusted.
            self.pairing_failed(other, PairError::Suspicious, true);
            return self.pairing_failed(id, PairError::Suspicious, true);
        }
        self.pairing = Some(id);
        if !joiner { if let Some(w) = &mut self.window { w.used = true } self.announce(); }
        let Some(Conn { phase: Phase::Pairing(p), .. }) = self.conns.get(&id) else { return };
        let (adds, limited) = (p.adds(), if p.adds() { p.other.headless } else { p.mine.headless });
        // The other one may be a Mac that brings old phones along, or one that is in our network already.
        let is_in = p.mine.net.is_some() && p.mine.net == p.other.net;
        let devices = p.mine.devices.saturating_add(if is_in { 1 } else { p.other.devices.max(1) });
        self.emit(Event::Compare { digits: p.digits(), name: clean_name(&p.other.name), os: clean_name(&p.other.os), devices, adds, limited });
    }

    fn answered(&mut self, yes: bool, limited: Option<bool>) {
        let Some(id) = self.pairing else { return };
        if !yes { return self.pairing_failed(id, PairError::Declined, true) }
        // With no network on either side the inviting one starts one now, so that its id can be confirmed.
        let start = matches!(self.conns.get(&id).map(|c| &c.phase), Some(Phase::Pairing(p)) if p.adds() && p.mine.net.is_none());
        let net = start.then(|| { let n = Network::start(&self.identity.signer, &self.my_name(), &self.config.os); let id = n.id; self.store.networks.push(n); id });
        let Some(Conn { phase: Phase::Pairing(p), wire, .. }) = self.conns.get_mut(&id) else { return };
        if net.is_some() { p.mine.net = net; self.started = net }
        if let Some(l) = limited.filter(|_| p.adds()) { p.other.headless = l }
        p.said_yes = true;
        wire.send(p.confirm());
        self.try_finish(id);
    }

    fn try_finish(&mut self, id: ConnId) {
        let Some(Conn { phase: Phase::Pairing(p), spki, dialled, .. }) = self.conns.get(&id) else { return };
        if !p.said_yes || !p.heard_yes { return }
        let (adds, dialled, spki, other) = (p.adds(), *dialled, spki.clone(), p.other.clone());
        let Some(net) = (if adds { p.mine.net } else { p.other.net }) else {
            // The other side started its network only now; its confirm carries the id.
            return;
        };
        let name = clean_name(&other.name);
        if adds {
            let role = if other.headless { Role::Limited } else { Role::Full };
            let signer = &self.identity.signer;
            let Some(n) = self.store.networks.iter_mut().find(|n| n.id == net) else { return };
            match n.add(signer, &spki, role, &name, &clean_name(&other.os)) {
                Ok(s) => self.spread(net, &[s], None),
                Err(_) => return self.pairing_failed(id, PairError::NotAllowed, true),
            }
        } else if self.net(&net).is_none() { self.store.networks.push(Network::unknown(net)) }
        let peer = self.conns[&id].peer;
        let k = self.store.known.entry(peer).or_default();
        // Should the connection break now, we go back for the rest.
        if !adds { k.promised = Some(b64(net)) }
        (k.name, k.os, k.off) = (name.clone(), clean_name(&other.os), false);
        self.pairing = None;
        self.started = None;
        self.joining = false;
        self.switch_window();
        self.emit(Event::Paired { name });
        let c = self.conns.get_mut(&id).unwrap();
        c.nets = vec![net];
        c.opened = sys::running(); // comparing digits took its time
        c.phase = Phase::Syncing(Sync::default());
        self.save();
        if dialled { self.summarise(id) }
    }

    // ---- comparing statements

    fn summary(&self, nets: &[Hash]) -> Message {
        Message::NetState(NetState { nets: nets.iter().filter_map(|id| self.net(id)).map(|n| NetSummary { count: n.len() as u32, digest: b64(n.digest()), net: b64(n.id) }).collect() })
    }

    fn summarise(&mut self, id: ConnId) {
        let c = &self.conns[&id];
        c.wire.send(self.summary(&c.nets));
        let sent = c.nets.iter().filter_map(|n| Some((*n, self.net(n)?.digest()))).collect();
        if let Some(Conn { phase: Phase::Syncing(s), .. }) = self.conns.get_mut(&id) { s.digests = sent }
    }

    fn compared(&mut self, id: ConnId, theirs: NetState) {
        let Some(c) = self.conns.get(&id) else { return };
        let none = BTreeMap::new();
        // Once, at the start.
        let digests = match &c.phase { Phase::Called => &none, Phase::Syncing(s) if s.sent == 0 => &s.digests, _ => return self.drop_conn(id, "unexpected summary") };
        let answer = !c.dialled;
        let mut named = BTreeSet::new();
        let both: Vec<(Hash, bool)> = theirs.nets.iter().filter(|s| named.insert(&s.net)).filter_map(|s| { let net = unb64_32(&s.net)?; let n = self.net(&net)?; Some((net, unb64_32(&s.digest) == Some(digests.get(&net).copied().unwrap_or_else(|| n.digest())))) }).collect();
        if both.is_empty() { c.wire.send(Message::error("unauthorized", "no common network")); return self.drop_conn(id, "no common network") }
        let nets: Vec<Hash> = both.iter().map(|b| b.0).collect();
        if answer { c.wire.send(self.summary(&nets)) }
        let (me, peer) = (self.me, c.peer);
        let equal = both.iter().all(|b| b.1);
        // What a member lacks it gets at once; anybody else only what shows that we belong.
        let mut out = vec![];
        let mut partial = vec![];
        if !equal { for net in &nets {
            let n = self.net(net).unwrap();
            if n.view().role(peer).is_some() { out.extend(ordered(n.statements())) } else { partial.push(*net); out.extend(ordered(n.proof(me, peer).into_iter())) }
        } }
        let c = self.conns.get_mut(&id).unwrap();
        c.nets = nets;
        let late = if let Phase::Syncing(s) = &mut c.phase { std::mem::take(&mut s.late) } else { vec![] };
        c.phase = Phase::Syncing(Sync { sent: 1, partial, late, ..Sync::default() });
        if equal { return self.agreed(id) }
        for m in out { c.wire.send(m) }
        c.wire.send(Message::NetDone(Empty {}));
    }

    fn statement(&mut self, id: ConnId, s: Statement) {
        match self.conns.get_mut(&id) {
            Some(Conn { phase: Phase::Syncing(sync), .. }) => { sync.size += s.bytes.len(); if sync.size > 8 << 20 { return self.drop_conn(id, "too many statements") } sync.inbox.push(s) }
            Some(Conn { phase: Phase::Up(_) | Phase::Greeting, .. }) => self.take(vec![s], id),
            _ => {}
        }
    }

    /// Takes over what is new, whoever brings it, and passes it on.
    fn take(&mut self, incoming: Vec<Statement>, from: ConnId) {
        let before = self.members();
        let was_in: Vec<Hash> = self.store.networks.iter().filter(|n| n.view().role(self.me).is_some()).map(|n| n.id).collect();
        let mut news = vec![];
        for n in &mut self.store.networks { let net = n.id; let ids = n.take(incoming.iter().filter(|s| s.net == net).cloned()); if !ids.is_empty() { news.push((n.id, ids)) } }
        if news.is_empty() { return }
        self.save();
        for (net, ids) in news { self.spread(net, &ids, Some(from)) }
        for net in was_in {
            let Some(n) = self.net(&net) else { continue };
            let v = n.view();
            if v.role(self.me).is_none() { let by = v.removed_by(self.me).map_or_else(|| "?".into(), |k| self.name_of(k)); self.emit(Event::Removed { by }) }
        }
        for (key, (m, _)) in self.members() { if key != self.me && !before.contains_key(&key) && before.contains_key(&self.me) { self.emit(Event::Joined { name: m.name, by: self.name_of(m.added_by) }) } }
        self.changed();
    }

    fn done(&mut self, id: ConnId) {
        let Some(Conn { phase: Phase::Syncing(s), .. }) = self.conns.get_mut(&id) else { return };
        s.got += 1;
        let (got, inbox, partial) = (s.got, std::mem::take(&mut s.inbox), std::mem::take(&mut s.partial));
        self.take(inbox, id);
        if got == 1 {
            // Second round: whoever turned out to belong gets the rest.
            let Some(c) = self.conns.get(&id) else { return };
            for net in partial { if let Some(n) = self.net(&net) { if n.view().role(c.peer).is_some() { for m in ordered(n.statements()) { c.wire.send(m) } } } }
            c.wire.send(Message::NetDone(Empty {}));
            if let Some(Conn { phase: Phase::Syncing(s), .. }) = self.conns.get_mut(&id) { s.sent = 2 }
        } else { self.agreed(id) }
    }

    fn agreed(&mut self, id: ConnId) {
        let Some(c) = self.conns.get(&id) else { return };
        let peer = c.peer;
        let nets: Vec<Hash> = self.shared(peer).into_iter().filter(|n| c.nets.contains(n)).collect();
        if nets.is_empty() || self.is_off(peer) {
            c.wire.send(Message::error("unauthorized", "not a member"));
            // Everything is compared, and it doesn't know us.
            if nets.is_empty() { self.forget_promise(peer) }
            return self.drop_conn(id, "not a member")
        }
        let dialled = c.dialled;
        let c = self.conns.get_mut(&id).unwrap();
        c.nets = nets;
        if let Phase::Syncing(s) = &mut c.phase { for m in std::mem::take(&mut s.late) { c.wire.send(m) } }
        c.phase = Phase::Greeting;
        self.informed.insert(peer);
        if let Some(k) = self.store.known.get_mut(&peer) { k.promised = None }
        if dialled { self.seq += 1; let h = self.hello(); self.conns[&id].wire.send(h) }
    }

    /// A device let us in but never got our yes, so there's nothing to go back for.
    fn forget_promise(&mut self, peer: Key) {
        let Some(net) = self.promised(peer) else { return };
        if let Some(k) = self.store.known.get_mut(&peer) { k.promised = None }
        let me = self.me;
        self.store.networks.retain(|n| n.id != net || n.view().knows(me));
        self.save();
        self.emit(Event::PairingFailed(PairError::Lost));
    }

    // ---- hello, and one connection per device

    fn hello(&self) -> Message {
        Message::Hello(Hello {
            app_version: self.config.version.clone(), current: self.order.current(sys::running()), device_name: self.my_name(), features: vec!["files".into()], highest: self.order.highest, images: vec![],
            mode: self.mode.name().into(), now: sys::wall(), os: self.config.os.clone(), protocol_version: syncliko_protocol::VERSION, run: self.run_id.clone(), seq: self.seq,
        })
    }

    /// Tells connected devices what changed about us, for instance a higher stamp.
    fn greet_again(&self, except: Option<ConnId>) { let h = self.hello(); for (id, c) in &self.conns { if Some(*id) != except && matches!(c.phase, Phase::Up(_)) { c.wire.send(h.clone()) } } }

    fn greeted(&mut self, id: ConnId, h: Hello) {
        let Some(c) = self.conns.get(&id) else { return };
        let (peer, limited) = (c.peer, self.is_limited(c.peer));
        if !limited && (!self.order.learn(h.highest) || h.current.as_ref().is_some_and(|c| !self.order.learn(c.stamp))) { return self.drop_conn(id, "a stamp out of range") }
        if let Phase::Up(old) = &c.phase {
            let higher = !limited && h.highest > old.highest;
            let (mode, name) = (old.mode != h.mode, h.device_name.clone());
            if let Some(Conn { phase: Phase::Up(old), .. }) = self.conns.get_mut(&id) { old.mode = h.mode.clone(); old.highest = old.highest.max(h.highest); old.device_name = name.clone() }
            self.store.known.entry(peer).or_default().name = clean_name(&name);
            if higher { self.pass_on_highest(id, h.highest) }
            if mode { self.emit(Event::Changed); if h.mode == "auto" { self.bring_up_to_date(id) } }
            return;
        }
        if !matches!(c.phase, Phase::Greeting) || h.protocol_version != syncliko_protocol::VERSION { return self.drop_conn(id, "unexpected hello") }
        if !c.dialled {
            // Two devices that call each other at the same time keep the call of the one with the greater key.
            let mine_waits = self.conns.iter().any(|(i, o)| *i != id && o.peer == peer && o.dialled && matches!(o.phase, Phase::Greeting));
            if mine_waits && self.me > peer { c.wire.send(Message::error("busy", "already calling you")); return self.drop_conn(id, "both called") }
            let calls = self.calls.entry(peer).or_default();
            if calls.iter().any(|(run, seq)| *run == h.run && h.seq <= *seq) { return self.drop_conn(id, "an old call") }
            // Run A, then B, then A again: two machines with one key.
            if calls.back().is_some_and(|(run, _)| *run != h.run) && calls.iter().any(|(run, _)| *run == h.run) { self.emit(Event::Cloned { name: self.name_of(peer) }); return self.drop_conn(id, "a copied key") }
            let calls = self.calls.entry(peer).or_default();
            calls.retain(|(run, _)| *run != h.run);
            calls.push_back((h.run.clone(), h.seq));
            if calls.len() > 4 { calls.pop_front(); }
            let answer = self.hello();
            self.conns[&id].wire.send(answer);
        }
        for other in self.conns.iter().filter(|(i, o)| **i != id && o.peer == peer && !matches!(o.phase, Phase::Pairing(_))).map(|(i, _)| *i).collect::<Vec<_>>() { self.drop_conn(other, "replaced") }
        self.connected(id, h, limited);
    }

    fn connected(&mut self, id: ConnId, h: Hello, limited: bool) {
        let now = sys::running();
        let peer = self.conns[&id].peer;
        let skew = h.now as i64 - sys::wall() as i64;
        if skew.abs() > 120_000 { self.emit(Event::WrongClock { name: clean_name(&h.device_name), by: skew }) }
        let k = self.store.known.entry(peer).or_default();
        (k.name, k.os, k.seen) = (clean_name(&h.device_name), clean_name(&h.os), sys::wall());
        self.dials.remove(&peer);
        self.last_contact = now;
        let theirs = h.current.clone().filter(|_| !limited);
        let c = self.conns.get_mut(&id).unwrap();
        c.phase = Phase::Up(Box::new(h.clone()));
        if let (Some(t), Some(held)) = (&theirs, &mut self.held) { self.order.raised(&t.id, t.stamp); if held.clip.header.id == t.id { held.clip.header.stamp = held.clip.header.stamp.max(t.stamp) } }
        let raised = self.order.settle(theirs.as_ref(), now);
        if let (Some(stamp), Some(held)) = (raised, &mut self.held) { held.clip.header.stamp = stamp }
        if raised.is_some() { self.greet_again(None) } else if !limited { self.pass_on_highest(id, h.highest) }
        self.save();
        self.share_addresses(Some(id), None);
        self.introduce(id);
        self.bring_up_to_date(id);
        self.with_files(peer, |f, w| if let Some(w) = w { f.attached(w) });
        self.emit(Event::Changed);
    }

    fn pass_on_highest(&mut self, from: ConnId, highest: u64) {
        let news = self.conns.iter().any(|(i, c)| *i != from && matches!(&c.phase, Phase::Up(h) if h.highest < highest));
        if news { self.greet_again(Some(from)) }
        for c in self.conns.values_mut() { if let Phase::Up(h) = &mut c.phase { h.highest = h.highest.max(highest) } }
    }

    /// Devices that share only other networks with us don't get the clip, but copies made there must beat it here.
    fn tell_other_networks(&mut self, net: &Hash, stamp: u64) {
        let hello = self.hello();
        for c in self.conns.values_mut() { if let Phase::Up(h) = &mut c.phase { if h.highest < stamp { h.highest = stamp; if !c.nets.contains(net) { c.wire.send(hello.clone()) } } } }
    }

    /// Our current copy, if it's fresh and the device doesn't have it.
    fn bring_up_to_date(&mut self, id: ConnId) {
        let Some(Conn { phase: Phase::Up(h), .. }) = self.conns.get(&id) else { return };
        let Some(held) = &self.held else { return };
        if h.current.as_ref().is_some_and(|c| c.id == held.clip.header.id) || sys::running() - held.at > FRESH_MS || held.clip.header.only.is_some() { return }
        self.send_clip(Some(id));
    }

    fn share_addresses(&mut self, only: Option<ConnId>, except: Option<ConnId>) {
        let mine = Peer { endpoints: self.addresses.iter().map(|a| endpoint(*a, self.port)).collect(), key: self.me.to_string(), name: self.my_name(), os: self.config.os.clone(), seen: sys::wall() };
        for (id, c) in &self.conns {
            if !matches!(c.phase, Phase::Up(_)) || only.is_some_and(|o| o != *id) || except == Some(*id) { continue }
            let mut peers = vec![mine.clone()];
            if !self.is_limited(c.peer) && !self.is_limited(self.me) {
                for key in c.nets.iter().filter_map(|n| self.net(n)).flat_map(|n| n.view().members.keys().copied().collect::<Vec<_>>()).collect::<BTreeSet<_>>() {
                    if let Some(k) = self.store.known.get(&key).filter(|k| key != c.peer && key != self.me && !k.endpoints.is_empty()) {
                        peers.push(Peer { endpoints: k.endpoints.clone(), key: key.to_string(), name: k.name.clone(), os: k.os.clone(), seen: k.seen })
                    }
                }
            }
            for some in peers.chunks(16) { c.wire.send(Message::Peers(Peers { peers: some.to_vec() })) }
        }
    }

    /// Tells the others where a device is that has just connected. They got our list before it was on it, and without Bonjour they have
    /// nobody else to ask.
    fn introduce(&self, id: ConnId) {
        let Some(peer) = self.conns.get(&id).map(|c| c.peer).filter(|_| !self.is_limited(self.me)) else { return };
        let Some(k) = self.store.known.get(&peer).filter(|k| !k.endpoints.is_empty()) else { return };
        let card = Peer { endpoints: k.endpoints.clone(), key: peer.to_string(), name: k.name.clone(), os: k.os.clone(), seen: k.seen };
        for c in self.conns.values().filter(|c| matches!(c.phase, Phase::Up(_)) && c.peer != peer && !self.is_limited(c.peer)) {
            if c.nets.iter().any(|n| self.role(n, peer).is_some()) { c.wire.send(Message::Peers(Peers { peers: vec![card.clone()] })) }
        }
    }

    fn learn_addresses(&mut self, id: ConnId, p: Peers) {
        let Some(peer) = self.conns.get(&id).map(|c| c.peer) else { return };
        let (members, limited) = (self.members(), self.is_limited(peer));
        let mut first = false;
        for p in p.peers.into_iter().take(64) {
            let Some(key) = Key::parse(&p.key).filter(|k| *k != self.me && members.contains_key(k)) else { continue };
            // A limited device speaks only for itself.
            if limited && key != peer { continue }
            let k = self.store.known.entry(key).or_default();
            // A device knows best about itself; others only fill in what is newer.
            if key != peer && !k.endpoints.is_empty() && k.seen >= p.seen { continue }
            if key == peer { if let Some(d) = self.dials.get_mut(&key) { d.asleep = false } }
            let old = std::mem::take(&mut k.endpoints);
            k.endpoints = p.endpoints.into_iter().filter(|e| e.port != 0 && !e.host.is_empty() && e.host.len() < 256).take(8).collect();
            first |= old.is_empty() && !k.endpoints.is_empty();
            for e in old { if k.endpoints.len() < 8 && !k.endpoints.contains(&e) { k.endpoints.push(e) } }
            if k.name.is_empty() { k.name = clean_name(&p.name) }
        }
        self.save();
        // Those who connected a moment ago got our list without it. Only the first time, so it comes to an end.
        if first { self.share_addresses(None, Some(id)) }
    }

    // ---- clips

    /// Who gets a clip of `net` from us directly.
    fn takers(&self, net: &Hash, header: &ClipHeader) -> Vec<(ConnId, Key)> {
        self.conns.iter().filter(|(_, c)| {
            let Phase::Up(h) = &c.phase else { return false };
            let key = c.peer.to_string();
            let wanted = match &header.only { Some(only) => only.contains(&key), None => h.mode == "auto" && self.role(net, c.peer) == Some(Role::Full) };
            c.nets.contains(net) && h.mode != "paused" && wanted && key != header.origin && !header.to.contains(&c.peer.short())
        }).map(|(i, c)| (*i, c.peer)).collect()
    }

    /// Sends the current clip to everybody who lacks it, or to one device. Returns to how many.
    fn send_clip(&mut self, one: Option<ConnId>) -> usize {
        let Some(held) = &self.held else { return 0 };
        if self.mode == Mode::Paused || (sys::running() < self.hold_until && held.own && held.clip.header.only.is_none()) { return 0 }
        let mut sent = BTreeSet::new();
        for net in &held.nets {
            let mut h = held.clip.header.clone();
            if one.is_some() { h.to.clear() }
            let to: Vec<_> = self.takers(net, &h).into_iter().filter(|(i, k)| one.is_none_or(|o| o == *i) && !sent.contains(k)).collect();
            if to.is_empty() { continue }
            h.net = b64(net);
            h.to.push(self.me.short());
            h.to.extend(to.iter().map(|(_, k)| k.short()));
            // Whoever is switched off here shouldn't get it from somebody else either.
            h.to.extend(self.store.known.iter().filter(|(_, k)| k.off && held.own).map(|(k, _)| k.short()));
            h.to.sort(); h.to.dedup();
            for (id, k) in to { let _ = self.conns[&id].wire.control.send(Out::Clip(h.clone(), held.clip.content.clone(), held.at)); sent.insert(k); }
        }
        sent.len()
    }

    fn copied(&mut self, mut header: ClipHeader, content: Vec<u8>, only: Vec<Key>) -> usize {
        if content.len() as u64 > MAX_CLIP { return 0 }
        let now = sys::running();
        header.origin = self.me.to_string();
        // What goes to one device alone isn't what was copied last: that stays what it was, here and for whoever asks.
        let before = (!only.is_empty()).then(|| (self.order.clone(), self.held.take()));
        header.only = (!only.is_empty()).then(|| only.iter().map(Key::to_string).collect());
        header.stamp = self.order.copied(&header.id, &header.origin, sys::wall(), now);
        header.to = vec![];
        self.note(&header.id.clone());
        // Copied during a pause it stays here, also when the pause is over. It is newer than what the others have all the same.
        if self.mode == Mode::Paused {
            if let Some((order, held)) = before { (self.order, self.held) = (order, held) } else { self.held = None }
            self.save();
            return 0
        }
        let nets = self.store.networks.iter().filter(|n| n.view().role(self.me).is_some()).map(|n| n.id).collect();
        self.hold(Held { clip: Clip { header, content: Arc::new(content) }, nets, at: now, own: true });
        let sent = self.send_clip(None);
        if let Some((order, held)) = before { let highest = self.order.highest; (self.order, self.held) = (order, held); self.order.learn(highest); }
        self.save();
        sent
    }

    fn hold(&mut self, h: Held) { self.keep(h.clip.clone(), h.nets.clone()); self.held = Some(h) }
    fn keep(&mut self, c: Clip, nets: Vec<Hash>) { self.kept.push_back((c, nets)); if self.kept.len() > 3 { self.kept.pop_front(); } }
    fn note(&mut self, id: &str) { self.seen.push_back(id.to_owned()); if self.seen.len() > 128 { self.seen.pop_front(); } }

    fn clip(&mut self, id: ConnId, h: ClipHeader, first: Vec<u8>) {
        let Some(c) = self.conns.get(&id) else { return };
        let (peer, now) = (c.peer, sys::running());
        let Some(net) = unb64_32(&h.net).filter(|n| c.nets.contains(n)) else { return };
        if self.mode == Mode::Paused || h.size > MAX_CLIP || h.id.is_empty() || h.id.len() > 64 { return }
        let limited = self.role(&net, peer) != Some(Role::Full);
        if !limited && !self.order.learn(h.stamp) { return self.drop_conn(id, "a stamp out of range") }
        if !limited { self.tell_other_networks(&net, h.stamp) }
        let Some(c) = self.conns.get(&id) else { return };
        let done = Message::Ack(Ack { device: self.me.to_string(), id: h.id.clone() });
        if self.seen.contains(&h.id) || h.origin == self.me.to_string() { if !limited { self.order.raised(&h.id, h.stamp) } return c.wire.send(done) }
        if h.only.as_ref().is_some_and(|o| !o.contains(&self.me.to_string())) { return }
        if let Some(f) = self.fetch.as_mut().filter(|f| f.header.id == h.id) { if f.conn != id && !f.others.contains(&id) { f.others.push(id) } return }
        // What a limited device claims about its place in the order counts for nothing.
        let stamp = if limited { 0 } else { h.stamp };
        let at = now.saturating_sub(h.age);
        if first.len() as u64 == h.size { return self.complete(id, h, first, at) }
        // A big one: only one device sends the content, and only the newest copy matters.
        if first.is_empty() && self.fetch.as_ref().is_none_or(|f| f.stamp < stamp || now - f.asked > 30_000) {
            c.wire.send(Message::Want(At { id: h.id.clone(), offset: 0 }));
            self.fetch = Some(Fetch { header: h, stamp, conn: id, others: vec![], data: vec![], at, asked: now });
        }
    }

    fn chunk(&mut self, id: ConnId, a: At, data: Vec<u8>) {
        let Some(f) = self.fetch.as_mut().filter(|f| f.header.id == a.id && f.conn == id) else { return };
        if a.offset != f.data.len() as u64 || f.data.len() as u64 + data.len() as u64 > f.header.size { self.fetch = None; return }
        f.data.extend(data);
        f.asked = sys::running();
        if f.data.len() as u64 == f.header.size { let f = self.fetch.take().unwrap(); self.complete(id, f.header, f.data, f.at) }
    }

    fn complete(&mut self, id: ConnId, h: ClipHeader, content: Vec<u8>, at: u64) {
        let Some(c) = self.conns.get(&id) else { return };
        if hex(&sha256(&[&content])) != h.sha256 { return c.wire.send(Message::error("hashMismatch", h.id)) }
        c.wire.send(Message::Ack(Ack { device: self.me.to_string(), id: h.id.clone() }));
        let (peer, net, now) = (c.peer, unb64_32(&h.net).unwrap_or_default(), sys::running());
        self.note(&h.id.clone());
        let clip = Clip { header: h.clone(), content: Arc::new(content) };
        let from = Key::parse(&h.origin).filter(|k| self.members().contains_key(k)).unwrap_or(peer);
        let name = self.name_of(from);
        // It may have been removed while a big one was on its way.
        let Some(role) = self.role(&net, peer) else { return };
        if role != Role::Full { return self.emit(Event::Offered { clip, from: self.name_of(peer) }) }
        // Not from a device that is switched off here, by whatever way it came.
        if self.is_off(from) { return }
        let age = now.saturating_sub(at);
        let apply = self.order.received(h.stamp, &h.origin, &h.id, age, now) && age < FRESH_MS;
        self.emit(Event::Clip { clip: clip.clone(), from: name, apply });
        if !apply { return }
        self.hold(Held { clip, nets: vec![net], at, own: false });
        // Limited devices don't pass anything on.
        if h.only.is_none() && self.role(&net, self.me) == Some(Role::Full) { self.send_clip(None); }
    }

    /// Whoever was sending a big clip can't go on: ask the next one that has it for the rest.
    fn refetch(&mut self, gone: ConnId) {
        let Some(f) = &mut self.fetch else { return };
        f.others.retain(|c| *c != gone && self.conns.contains_key(c));
        if f.conn != gone { return }
        if f.others.is_empty() { self.fetch = None; return }
        f.conn = f.others.remove(0);
        f.asked = sys::running();
        self.conns[&f.conn].wire.send(Message::Want(At { id: f.header.id.clone(), offset: f.data.len() as u64 }));
    }

    fn want(&mut self, id: ConnId, w: At) {
        let Some(c) = self.conns.get(&id) else { return };
        // Only to those it is meant for, and only in a network it was shared in: everybody hears the id of our current copy.
        let meant = |clip: &Clip, nets: &[Hash]| nets.iter().filter(|n| c.nets.contains(n)).filter_map(|n| self.role(n, c.peer))
            .any(|role| clip.header.only.as_ref().map_or(role == Role::Full, |o| o.contains(&c.peer.to_string())));
        let Some(clip) = self.kept.iter().find(|(k, nets)| k.header.id == w.id && meant(k, nets)).map(|(k, _)| k.clone()) else { return c.wire.send(Message::error("gone", w.id)) };
        let (out, Ok(permit)) = (c.wire.clips.clone(), c.wants.clone().try_acquire_owned()) else { return };
        tokio::spawn(async move {
            let _permit = permit;
            let mut offset = w.offset as usize;
            while offset < clip.content.len() {
                let end = (offset + CHUNK).min(clip.content.len());
                if out.send(Message::ClipChunk(At { id: w.id.clone(), offset: offset as u64 }, clip.content[offset..end].to_vec())).await.is_err() { return }
                offset = end;
            }
        });
    }

    fn give(&mut self, key: Key, yes: bool) {
        self.asked.remove(&key);
        let Some((id, _)) = self.up(key) else { return };
        let Some(held) = self.held.as_ref().filter(|_| yes) else { return self.conns[&id].wire.send(Message::error("rejected", if yes { "nothing copied yet" } else { "declined" })) };
        let nets = self.conns[&id].nets.clone();
        let Some(net) = nets.iter().find(|n| held.nets.contains(n)) else { return self.conns[&id].wire.send(Message::error("rejected", "nothing copied in this network")) };
        let (net, mut h) = (*net, held.clip.header.clone());
        (h.id, h.net, h.only, h.to) = (b64(random::<16>()), b64(&net), Some(vec![key.to_string()]), vec![]);
        let clip = Clip { header: h.clone(), content: held.clip.content.clone() };
        // Asked for on purpose, so its age doesn't matter.
        let _ = self.conns[&id].wire.control.send(Out::Clip(h, clip.content.clone(), sys::running()));
        self.keep(clip, vec![net]);
    }

    // ---- files

    fn with_files<T>(&mut self, key: Key, f: impl FnOnce(&mut Files, Option<&Wire>) -> T) -> T {
        let (folder, report) = (self.config.received.clone(), self.reports.clone());
        let files = self.files.entry(key).or_insert_with(|| Files::new(key, folder, report));
        let wire = self.conns.values().find(|c| c.peer == key && matches!(c.phase, Phase::Up(_))).map(|c| &c.wire);
        f(files, wire)
    }

    fn reported(&mut self, t: Transfer) {
        if matches!(t.state, FileState::Done(_) | FileState::Failed(_)) { self.with_files(t.peer, |f, w| f.ended(&t, w)) }
        self.emit(Event::File(t));
    }

    // ---- connections

    fn accept(&mut self, tcp: tokio::net::TcpStream, from: SocketAddr) {
        let (tls, inner) = (self.tls.clone(), self.inner.clone());
        let task = tokio::spawn(async move { let _ = inner.send(Inner::Accepted(tls.accept(tcp).await, from)); });
        self.handshakes.retain(|h| !h.is_finished());
        // Ours take a moment. Whoever only holds the line makes room.
        if self.handshakes.len() >= MOST_HANDSHAKES { if let Some(h) = self.handshakes.pop_front() { h.abort() } }
        self.handshakes.push_back(task.abort_handle());
    }

    fn inner(&mut self, i: Inner) {
        match i {
            Inner::Accepted(Ok(s), from) => {
                if s.peer == self.me { return }
                // Strangers share four places. Whoever the statements name has one of its own, so it can't be shut out.
                let known = self.store.networks.iter().any(|n| n.view().knows(s.peer));
                let strangers = self.conns.values().filter(|c| !c.dialled && matches!(c.phase, Phase::Called | Phase::Pairing(_)) && !self.store.networks.iter().any(|n| n.view().knows(c.peer))).count();
                if !known && strangers >= 4 || self.conns.values().filter(|c| c.peer == s.peer).count() >= 8 { return }
                self.open(s, false, vec![], Phase::Called, sys::is_overlay(from.ip()));
            }
            Inner::Accepted(Err(_), _) => {}
            Inner::Dialled { whom, result } => self.dialled(whom, result),
        }
    }

    fn open(&mut self, s: Secured, dialled: bool, nets: Vec<Hash>, phase: Phase, overlay: bool) -> ConnId {
        let id = self.next_conn;
        self.next_conn += 1;
        let (wire, peer, spki) = conn::run(id, s, self.frames.clone());
        let now = sys::running();
        self.conns.insert(id, Conn { wire, peer, spki, dialled, opened: now, nets, phase, overlay, ping: now, probe: 0, wants: Arc::new(tokio::sync::Semaphore::new(4)) });
        id
    }

    fn dial(&self, whom: Whom, key: Option<Key>, places: Vec<Endpoint>) {
        let (tls, inner) = (self.tls.clone(), self.inner.clone());
        tokio::spawn(async move {
            // All addresses in one race, the likely ones first. Only the winner is used.
            let (tx, mut rx) = mpsc::channel(places.len().max(1));
            let mut tasks = tokio::task::JoinSet::new();
            for (i, p) in places.into_iter().enumerate() {
                let (tls, tx) = (tls.clone(), tx.clone());
                tasks.spawn(async move {
                    tokio::time::sleep(Duration::from_millis(200 * i as u64)).await;
                    let r = tls.connect((&p.host, p.port), key).await;
                    let _ = tx.send(r.map(|s| (s, p))).await;
                });
            }
            drop(tx);
            let mut result = Err(io::Error::from(io::ErrorKind::HostUnreachable));
            while let Some(r) = rx.recv().await { let won = r.is_ok(); result = r; if won { break } }
            tasks.abort_all();
            let _ = inner.send(Inner::Dialled { whom, result });
        });
    }

    fn dialled(&mut self, whom: Whom, result: io::Result<(Secured, Endpoint)>) {
        if sys::running() < self.quiet_until {
            // We're about to sleep. Nothing may stay marked as under way.
            for d in self.dials.values_mut() { d.busy = false }
            if matches!(whom, Whom::Pair(_, a) if a == self.attempt && self.joining) { self.joining = false; self.emit(Event::PairingFailed(PairError::Lost)) }
            return
        }
        // Given up while the call was under way.
        if matches!(whom, Whom::Pair(_, a) if a != self.attempt || !self.joining) { return }
        match (whom, result) {
            (Whom::Pair(p, _), Ok((s, e))) => {
                let (how, token, key) = *p;
                let card = self.card(key);
                let (pairing, first) = Pairing::join(how, self.me, key, token, card);
                let k = self.store.known.entry(key).or_default();
                if !k.endpoints.contains(&e) { k.endpoints.insert(0, e.clone()) }
                let id = self.open(s, true, vec![], Phase::Pairing(Box::new(pairing)), e.kind == "overlay");
                self.conns[&id].wire.send(first);
            }
            (Whom::Pair(..), Err(_)) => { self.joining = false; self.emit(Event::PairingFailed(PairError::Unreachable)) }
            (Whom::Member(key), Ok((s, e))) => {
                if let Some(d) = self.dials.get_mut(&key) { d.busy = false }
                if self.up(key).is_some() { return }
                // The address that worked comes first next time.
                if let Some(k) = self.store.known.get_mut(&key) { k.endpoints.retain(|x| *x != e); k.endpoints.insert(0, e.clone()) }
                let promised = self.promised(key);
                let nets: Vec<Hash> = self.store.networks.iter().filter(|n| n.view().knows(key) || promised == Some(n.id)).map(|n| n.id).collect();
                let id = self.open(s, true, nets, Phase::Syncing(Sync::default()), e.kind == "overlay");
                self.summarise(id);
            }
            (Whom::Member(key), Err(_)) => {
                self.pause(key);
            }
            (Whom::Found(instance, nets), Ok((s, e))) => {
                if let Some(f) = self.found.get_mut(&instance) { f.1 = Some(s.peer) }
                if s.peer == self.me || self.up(s.peer).is_some() { return }
                let id = self.open(s, true, nets, Phase::Syncing(Sync::default()), e.kind == "overlay");
                self.summarise(id);
            }
            (Whom::Found(..), Err(_)) => {}
        }
    }

    fn discovered(&mut self, f: Found) {
        let nets: Vec<Hash> = self.store.networks.iter().filter(|n| n.view().role(self.me).is_some() && f.tags.contains(&tag(&n.id, &f.instance))).map(|n| n.id).collect();
        let now = sys::running();
        let places: Vec<Endpoint> = f.addresses.iter().filter(|a| !matches!(a, IpAddr::V6(v) if v.segments()[0] & 0xffc0 == 0xfe80)).map(|a| endpoint(*a, f.port)).collect();
        let (key, tried) = self.found.get(&f.instance).map_or((None, 0), |(_, k, t)| (*k, *t));
        // The same once more is no reason to call a device that said it sleeps: something else on the network may answer for it, and wake it up for us.
        let is_news = self.found.get(&f.instance).is_none_or(|(old, _, _)| *old != f);
        self.found.insert(f.instance.clone(), (f.clone(), key, tried));
        if nets.is_empty() || places.is_empty() { return }
        if let Some(key) = key {
            let k = self.store.known.entry(key).or_default();
            for p in places { if !k.endpoints.contains(&p) { k.endpoints.insert(0, p); k.endpoints.truncate(8) } }
            if let Some(d) = self.dials.get_mut(&key).filter(|_| is_news) { (d.asleep, d.wait) = (false, 0); d.next = d.next.min(now + 500) }
        } else if tried == 0 || is_news && now - tried > 5_000 {
            self.found.get_mut(&f.instance).unwrap().2 = now;
            self.dial(Whom::Found(f.instance, nets), None, places);
        }
    }

    fn incoming(&mut self, id: ConnId, i: Incoming) {
        if !self.conns.contains_key(&id) { return }
        let m = match i {
            Incoming::Closed(why) => return self.closed(id, &why),
            Incoming::Raw(m, raw) => return self.pair_message(id, m, raw),
            Incoming::Message(m) => m,
        };
        let up = matches!(self.conns[&id].phase, Phase::Up(_));
        match m {
            Message::PairReveal(_) | Message::PairPending(_) | Message::PairAbort(_) => self.pair_message(id, m, vec![]),
            Message::PairConfirm(ref c) => {
                let net = c.net.as_deref().and_then(unb64_32);
                if let Some(Conn { phase: Phase::Pairing(p), .. }) = self.conns.get_mut(&id) { if !p.adds() && p.other.net.is_none() { p.other.net = net } }
                // A second yes after everything is settled is harmless.
                if matches!(self.conns[&id].phase, Phase::Pairing(_)) { self.pair_message(id, m, vec![]) }
            }
            Message::NetState(s) => self.compared(id, s),
            Message::NetStatement(h, payload) => { if let Some(s) = unb64(&h.sig).and_then(|sig| Statement::parse(payload, sig)) { self.statement(id, s) } }
            Message::NetDone(_) => self.done(id),
            Message::Hello(h) => self.greeted(id, h),
            Message::Bye(r) => { let peer = self.conns[&id].peer; if r.reason == "sleep" && up { self.dials.entry(peer).or_default().asleep = true } self.drop_conn(id, "said goodbye") }
            Message::Error(e) if !up => {
                let peer = self.conns[&id].peer;
                if e.code == "unauthorized" { self.forget_promise(peer) }
                if e.code == "busy" { if let Some(d) = self.dials.get_mut(&peer) { d.next = sys::running() + 5_000 } }
                self.drop_conn(id, &e.message)
            }
            Message::Error(e) if e.code == "gone" => self.refetch(id),
            // Only an answer to our question. Anybody could write something here for the user to read.
            Message::Error(e) if e.code == "rejected" => if sys::running() < self.asking_until && !self.is_limited(self.conns[&id].peer) { self.emit(Event::Refused(spoken(&e.message))) },
            Message::Pong(_) | Message::Error(_) => {}
            _ if !up => self.drop_conn(id, "not a member yet"),
            Message::Peers(p) => self.learn_addresses(id, p),
            Message::Clip(h, p) => self.clip(id, h, p),
            Message::ClipChunk(a, p) => self.chunk(id, a, p),
            Message::Want(w) => self.want(id, w),
            Message::Ack(a) => { let to = self.conns[&id].peer; self.emit(Event::Delivered { id: a.id, to: self.name_of(to) }) }
            Message::RequestLatest(_) => self.bring_up_to_date(id),
            Message::AskClip(_) => { let key = self.conns[&id].peer; 
                let private = self.held.as_ref().is_some_and(|h| h.clip.header.only.as_ref().is_some_and(|o| !o.contains(&key.to_string())));
                if self.mode == Mode::Paused || private { self.conns[&id].wire.send(Message::error("rejected", if private { "nothing to give" } else { "paused" })) }
                else if !self.is_limited(key) || self.given.get(&key).is_some_and(|t| sys::running() < *t) { self.give(key, true) }
                // Somebody may have closed the question without an answer; it has given up by then.
                else if self.asked.insert(key, sys::running()).is_none_or(|t| sys::running() - t > 60_000) { self.emit(Event::Asked { key, name: self.name_of(key) }) } }
            m @ (Message::FileOffer(_) | Message::FileAccept(_) | Message::FileChunk(..) | Message::FileEnd(_) | Message::FileProgress(_) | Message::FileDone(_) | Message::FileCancel(_)) => {
                let key = self.conns[&id].peer;
                let trusted = !self.is_limited(key);
                self.with_files(key, |f, w| if let Some(w) = w { f.received(m, w, trusted) })
            }
            _ => {}
        }
    }

    fn drop_conn(&mut self, id: ConnId, why: &str) { if let Some(c) = self.conns.get(&id) { c.wire.close() } self.closed(id, why) }

    fn close_peer(&mut self, key: Key) { for id in self.conns.iter().filter(|(_, c)| c.peer == key).map(|(i, _)| *i).collect::<Vec<_>>() { self.drop_conn(id, "switched off") } }

    fn closed(&mut self, id: ConnId, _why: &str) {
        if matches!(self.conns.get(&id).map(|c| &c.phase), Some(Phase::Pairing(_))) { return self.pairing_failed(id, PairError::Lost, false) }
        let Some(c) = self.conns.remove(&id) else { return };
        self.refetch(id);
        self.asked.remove(&c.peer);
        if !matches!(c.phase, Phase::Up(_)) { if c.dialled { self.pause(c.peer) } return }
        if let Some(k) = self.store.known.get_mut(&c.peer) { k.seen = sys::wall() }
        self.last_contact = self.last_contact.max(c.wire.heard.load(Ordering::Relaxed));
        if self.up(c.peer).is_none() { if let Some(f) = self.files.get_mut(&c.peer) { f.detached() } self.emit(Event::Changed) }
    }

    /// Calls `key` again a little later each time.
    fn pause(&mut self, key: Key) {
        let d = self.dials.entry(key).or_default();
        d.busy = false;
        if std::mem::take(&mut d.once) { d.asleep = true }
        d.wait = (d.wait * 2).clamp(1_000, 60_000);
        d.next = d.next.max(sys::running() + d.wait * 4 / 5 + d.wait * random::<1>()[0] as u64 / 640);
    }

    fn woke(&mut self) {
        let now = sys::running();
        self.quiet_until = 0;
        for c in self.conns.values().filter(|c| matches!(c.phase, Phase::Up(_))) { self.last_contact = self.last_contact.max(c.wire.heard.load(Ordering::Relaxed)) }
        // Two that slept would otherwise wait for each other.
        for d in self.dials.values_mut() { if d.asleep { (d.asleep, d.once) = (false, true) } (d.next, d.wait, d.busy) = (now, 0, false) }
        // Dead connections look alive after sleeping.
        for c in self.conns.values_mut().filter(|c| matches!(c.phase, Phase::Up(_))) { if c.probe == 0 { c.probe = now } c.wire.send(Message::Ping(Ping { t: sys::wall() })) }
        if self.last_contact != 0 && now - self.last_contact > 3_600_000 { self.hold_until = now + 3_000 }
    }

    fn tick(&mut self, now: u64) {
        if self.window.as_ref().is_some_and(|w| now > w.until) { if let Some(id) = self.pairing { self.pairing_failed(id, PairError::Expired, true) } self.switch_window() }
        for id in self.conns.keys().copied().collect::<Vec<_>>() {
            let Some(c) = self.conns.get_mut(&id) else { continue };
            let silent = now.saturating_sub(c.wire.heard.load(Ordering::Relaxed));
            match &c.phase {
                Phase::Up(_) if silent > 120_000 || c.probe != 0 && now - c.probe > 3_000 && c.wire.heard.load(Ordering::Relaxed) < c.probe => self.drop_conn(id, "silent"),
                Phase::Up(_) => { if c.probe != 0 && now - c.probe > 3_000 { c.probe = 0 } if now.saturating_sub(c.ping) >= 45_000 { c.ping = now; c.wire.send(Message::Ping(Ping { t: sys::wall() })) } }
                Phase::Pairing(p) if p.is_ready() => { if now - c.opened > 300_000 { self.pairing_failed(id, PairError::Expired, true) } }
                Phase::Pairing(_) => { if now - c.opened > 15_000 { self.pairing_failed(id, PairError::Lost, true) } }
                _ => { if now - c.opened > 15_000 { self.drop_conn(id, "too slow") } }
            }
        }
        if self.hold_until != 0 && now >= self.hold_until { self.hold_until = 0; let sent = if self.held.as_ref().is_some_and(|h| now - h.at < FRESH_MS) { self.send_clip(None) } else { 0 }; if let Some(r) = self.held_reply.take() { let _ = r.send(sent); } }
        if self.fetch.as_ref().is_some_and(|f| now.saturating_sub(f.asked) > 60_000) { self.fetch = None }
        if now % 5_000 < TICK.as_millis() as u64 {
            let a = sys::addresses();
            if a != self.addresses { self.addresses = a; self.share_addresses(None, None); self.announce(); for d in self.dials.values_mut() { (d.next, d.wait) = (now, 0) } }
        }
        if now < self.quiet_until { return }
        // Call everybody who isn't here.
        let mut calls = vec![];
        let promising: Vec<Key> = self.store.known.iter().filter(|(_, k)| k.promised.is_some()).map(|(k, _)| *k).collect();
        for key in self.members().into_keys().filter(|k| *k != self.me).chain(promising).collect::<BTreeSet<_>>() {
            if self.is_off(key) || self.conns.values().any(|c| c.peer == key) { continue }
            let Some(places) = self.store.known.get(&key).map(|k| k.endpoints.clone()).filter(|e| !e.is_empty()) else { continue };
            // The one with the greater key calls at once, the other gives it two seconds.
            let first = if self.me > key { now } else { now + 2_000 };
            let d = self.dials.entry(key).or_insert(Dial { next: first, ..Dial::default() });
            if d.busy || d.asleep || now < d.next { continue }
            d.busy = true;
            calls.push((key, places));
        }
        for (key, places) in calls { self.dial(Whom::Member(key), Some(key), places) }
    }
}

fn wrap(s: &Statement) -> Message { Message::NetStatement(NetStatement { sig: b64(&s.signature) }, s.bytes.clone()) }

/// Removals first, so that whoever stops halfway knows who is out.
fn ordered<'a>(all: impl Iterator<Item = &'a Statement>) -> Vec<Message> {
    let mut all: Vec<&Statement> = all.collect();
    all.sort_by_key(|s| !matches!(s.body, syncliko_protocol::statement::Body::Remove { .. }));
    all.into_iter().map(wrap).collect()
}
