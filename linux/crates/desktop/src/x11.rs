//! X11 sessions, and GNOME through Xwayland: Mutter passes every copy on to X11 programs, also to those without a window in front.

use crate::board::{Backend, Copied, OWN, Put, SECRET, SETTLE, TEXT, choose, made};
use std::collections::HashMap;
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};
use syncliko_protocol::MAX_CLIP;
use tokio::sync::mpsc;
use x11rb::connection::{Connection, RequestConnection};
use x11rb::protocol::Event;
use x11rb::protocol::xfixes::{ConnectionExt as _, SelectionEventMask};
use x11rb::protocol::xproto::*;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{COPY_DEPTH_FROM_PARENT, CURRENT_TIME, NONE};

x11rb::atom_manager! {
    Atoms: AtomsCookie { CLIPBOARD, TARGETS, TIMESTAMP, INCR, ATOM, INTEGER, SYNCLIKO_DATA, }
}

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

pub struct X11 { puts: std::sync::mpsc::Sender<Put>, bell: UnixStream }

impl Backend for X11 { fn put(&self, p: Put) { let _ = self.puts.send(p); let _ = (&self.bell).write(&[1]); } }

pub fn open(copies: mpsc::UnboundedSender<Copied>) -> Option<X11> {
    let (puts, puts_rx) = std::sync::mpsc::channel();
    let (bell, ring) = UnixStream::pair().ok()?;
    let _ = ring.set_nonblocking(true);
    let mut s = Session::new().ok()?;
    std::thread::spawn(move || {
        loop {
            if let Err(e) = s.run(&copies, &puts_rx, &ring) { eprintln!("clipboard: {e}") }
            if copies.is_closed() { return }
            // Xwayland can crash and comes back when somebody connects.
            s = loop { std::thread::sleep(Duration::from_secs(3)); if let Ok(s) = Session::new() { break s } if copies.is_closed() { return } };
        }
    });
    Some(X11 { puts, bell })
}

/// A big content on its way to a program that asked for it.
struct Sending { data: std::sync::Arc<Vec<u8>>, at: usize, kind: Atom, since: Instant }

struct Session { c: RustConnection, window: Window, a: Atoms, names: HashMap<Atom, String>, own: Vec<(Atom, std::sync::Arc<Vec<u8>>)>, owned_at: Timestamp, sending: HashMap<(Window, Atom), Sending>, later: Vec<Event> }

impl Session {
    fn new() -> Result<Session> {
        let (c, n) = x11rb::connect(None)?;
        let a = Atoms::new(&c)?.reply()?;
        c.xfixes_query_version(5, 0)?.reply()?;
        let (window, root) = (c.generate_id()?, c.setup().roots[n].root);
        c.create_window(COPY_DEPTH_FROM_PARENT, window, root, 0, 0, 1, 1, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE))?.check()?;
        c.xfixes_select_selection_input(window, a.CLIPBOARD, SelectionEventMask::SET_SELECTION_OWNER)?.check()?;
        Ok(Session { c, window, a, names: HashMap::new(), own: vec![], owned_at: 0, sending: HashMap::new(), later: vec![] })
    }

    fn atom(&self, name: &str) -> Result<Atom> { Ok(self.c.intern_atom(false, name.as_bytes())?.reply()?.atom) }
    fn name(&mut self, a: Atom) -> Result<String> {
        if let Some(n) = self.names.get(&a) { return Ok(n.clone()) }
        let n = String::from_utf8_lossy(&self.c.get_atom_name(a)?.reply()?.name).into_owned();
        self.names.insert(a, n.clone());
        Ok(n)
    }

    /// The next event, or None after `wait` or when the bell rings.
    fn next(&mut self, wait: Duration, ring: Option<&UnixStream>) -> Result<Option<Event>> {
        if let Some(e) = self.c.poll_for_event()? { return Ok(Some(e)) }
        self.c.flush()?;
        let mut fds = vec![libc::pollfd { fd: self.c.stream().as_raw_fd(), events: libc::POLLIN, revents: 0 }];
        if let Some(r) = ring { fds.push(libc::pollfd { fd: r.as_raw_fd(), events: libc::POLLIN, revents: 0 }) }
        // SAFETY: the array is valid for its length during the call.
        unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, wait.as_millis().min(60_000) as i32) };
        Ok(self.c.poll_for_event()?)
    }

    fn run(&mut self, copies: &mpsc::UnboundedSender<Copied>, puts: &std::sync::mpsc::Receiver<Put>, ring: &UnixStream) -> Result<()> {
        let (mut read_at, mut put): (Option<Instant>, Option<Put>) = (None, None);
        loop {
            let mut buffer = [0; 64];
            while (&*ring).read(&mut buffer).is_ok_and(|n| n > 0) {}
            if let Some(p) = puts.try_iter().last() { put = Some(p) }
            // What was copied here a moment ago is newer. It is read first, and only if it turns out to be nothing new, ours goes there.
            if read_at.is_none() { if let Some(p) = put.take() { self.take_over(p)? } }
            let wait = read_at.map_or(Duration::from_secs(10), |t| t.saturating_duration_since(Instant::now()));
            if read_at.is_some() && wait.is_zero() {
                read_at = None;
                if let Some(c) = self.read()? { put = None; if copies.send(c).is_err() { return Ok(()) } }
                continue;
            }
            let e = if self.later.is_empty() { self.next(wait, Some(ring))? } else { Some(self.later.remove(0)) };
            match e {
                // It may tell of somebody from before we took over.
                Some(Event::XfixesSelectionNotify(n)) => if n.owner != self.window && (n.owner == NONE || self.c.get_selection_owner(self.a.CLIPBOARD)?.reply()?.owner != self.window) { self.own.clear(); read_at = (n.owner != NONE).then(|| Instant::now() + SETTLE) },
                Some(e) => self.serve(e)?,
                None => {}
            }
            self.sending.retain(|_, s| s.since.elapsed() < Duration::from_secs(30));
            if copies.is_closed() { return Ok(()) }
        }
    }

    /// Reads one type of the clipboard.
    fn fetch(&mut self, target: Atom) -> Result<Option<Vec<u8>>> {
        let (w, p) = (self.window, self.a.SYNCLIKO_DATA);
        self.c.delete_property(w, p)?;
        self.c.convert_selection(w, self.a.CLIPBOARD, target, p, CURRENT_TIME)?;
        let end = Instant::now() + Duration::from_secs(5);
        loop {
            let left = end.saturating_duration_since(Instant::now());
            if left.is_zero() { return Ok(None) }
            match self.next(left, None)? {
                Some(Event::SelectionNotify(n)) if n.requestor == w => { if n.property == NONE { return Ok(None) } break }
                Some(e @ (Event::XfixesSelectionNotify(_) | Event::SelectionRequest(_))) => self.later.push(e),
                _ => {}
            }
        }
        let r = self.c.get_property(true, w, p, AtomEnum::ANY, 0, u32::MAX / 4)?.reply()?;
        if r.type_ != self.a.INCR { return Ok(Some(r.value)) }
        // In pieces; deleting the property asks for the next one.
        let mut data = vec![];
        let mut end = Instant::now() + Duration::from_secs(10);
        while Instant::now() < end {
            match self.next(end.saturating_duration_since(Instant::now()), None)? {
                Some(Event::PropertyNotify(n)) if n.window == w && n.atom == p && n.state == Property::NEW_VALUE => {
                    let r = self.c.get_property(true, w, p, AtomEnum::ANY, 0, u32::MAX / 4)?.reply()?;
                    if r.value.is_empty() { return Ok(Some(data)) }
                    data.extend(r.value);
                    if data.len() as u64 > MAX_CLIP { return Ok(None) }
                    end = Instant::now() + Duration::from_secs(10);
                }
                Some(e @ (Event::XfixesSelectionNotify(_) | Event::SelectionRequest(_))) => self.later.push(e),
                _ => {}
            }
        }
        Ok(None)
    }

    fn read(&mut self) -> Result<Option<Copied>> {
        let Some(raw) = self.fetch(self.a.TARGETS)? else { return Ok(None) };
        let mut types = vec![];
        for a in raw.chunks_exact(4).take(64) { let a = u32::from_ne_bytes(a.try_into().unwrap()); if a != NONE { types.push(self.name(a)?) } }
        if types.iter().any(|t| t == OWN) { return Ok(None) }
        let Some((kind, mime)) = choose(&types) else { return Ok(None) };
        let secret = types.iter().any(|t| t == SECRET);
        let target = self.atom(mime)?;
        Ok(self.fetch(target)?.and_then(|d| made(kind, mime, d, secret)))
    }

    fn take_over(&mut self, p: Put) -> Result<()> {
        let mut own = vec![];
        for (t, d) in p.types {
            let d = std::sync::Arc::new(d);
            // Not as STRING: that is Latin-1, and Mutter would garble other scripts.
            let names = if t.starts_with("text/") { TEXT.to_vec() } else { vec![t.as_str()] };
            for n in names { own.push((self.atom(n)?, d.clone())) }
        }
        if p.secret { own.push((self.atom(SECRET)?, std::sync::Arc::new(b"secret".to_vec()))) }
        own.push((self.atom(OWN)?, std::sync::Arc::new(b"1".to_vec())));
        self.own = own;
        // A property change tells the server's time.
        self.c.change_property8(PropMode::APPEND, self.window, self.a.TIMESTAMP, AtomEnum::STRING, &[])?;
        let end = Instant::now() + Duration::from_secs(2);
        self.owned_at = loop {
            match self.next(end.saturating_duration_since(Instant::now()), None)? {
                Some(Event::PropertyNotify(n)) if n.window == self.window && n.atom == self.a.TIMESTAMP => break n.time,
                Some(e) => self.later.push(e),
                None if Instant::now() >= end => break CURRENT_TIME,
                None => {}
            }
        };
        self.c.set_selection_owner(self.window, self.a.CLIPBOARD, self.owned_at)?.check()?;
        Ok(())
    }

    /// Answers programs that paste.
    fn serve(&mut self, e: Event) -> Result<()> {
        match e {
            Event::SelectionRequest(r) => {
                let property = if r.property == NONE { r.target } else { r.property };
                let done = if self.own.is_empty() || r.selection != self.a.CLIPBOARD { false }
                    else if r.target == self.a.TARGETS { let mut all = vec![self.a.TARGETS, self.a.TIMESTAMP]; all.extend(self.own.iter().map(|o| o.0)); self.c.change_property32(PropMode::REPLACE, r.requestor, property, AtomEnum::ATOM, &all)?; true }
                    else if r.target == self.a.TIMESTAMP { self.c.change_property32(PropMode::REPLACE, r.requestor, property, AtomEnum::INTEGER, &[self.owned_at])?; true }
                    else if let Some((_, d)) = self.own.iter().find(|o| o.0 == r.target).cloned() { self.give(r.requestor, property, r.target, d)?; true }
                    else { false };
                let n = SelectionNotifyEvent { response_type: SELECTION_NOTIFY_EVENT, sequence: 0, time: r.time, requestor: r.requestor, selection: r.selection, target: r.target, property: if done { property } else { NONE } };
                self.c.send_event(false, r.requestor, EventMask::NO_EVENT, n)?;
                self.c.flush()?;
            }
            Event::PropertyNotify(n) if n.state == Property::DELETE => {
                let key = (n.window, n.atom);
                let Some(s) = self.sending.get_mut(&key) else { return Ok(()) };
                let end = (s.at + PIECE).min(s.data.len());
                self.c.change_property8(PropMode::REPLACE, n.window, n.atom, s.kind, &s.data[s.at..end])?;
                self.c.flush()?;
                (s.since, s.at) = (Instant::now(), if s.at == end { usize::MAX } else { end });
                if s.at == usize::MAX { self.sending.remove(&key); }
            }
            _ => {}
        }
        Ok(())
    }

    /// In one piece if the server takes it (16 MB as a rule), which every program understands; else in several.
    fn give(&mut self, to: Window, property: Atom, kind: Atom, data: std::sync::Arc<Vec<u8>>) -> Result<()> {
        if data.len() + 1024 < self.c.maximum_request_bytes() { self.c.change_property8(PropMode::REPLACE, to, property, kind, &data)?; return Ok(()) }
        self.c.change_window_attributes(to, &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE))?;
        self.c.change_property32(PropMode::REPLACE, to, property, self.a.INCR, &[data.len() as u32])?;
        self.sending.insert((to, property), Sending { data, at: 0, kind, since: Instant::now() });
        Ok(())
    }
}

/// What xclip uses, too.
const PIECE: usize = 1_048_575;
