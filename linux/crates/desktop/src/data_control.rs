//! KDE, Sway, Hyprland, niri, COSMIC: ext-data-control-v1 or its older wlr version.

use crate::board::{Backend, Copied, OWN, Put, SETTLE, choose, made};
use std::io::Read;
use std::os::fd::AsRawFd;
use std::time::Duration;
use syncliko_protocol::MAX_CLIP;
use tokio::sync::mpsc;
use wl_clipboard_rs::copy::{self, MimeSource, MimeType, Options, Source};
use wl_clipboard_rs::paste::Seat;
use wl_clipboard_rs::watch::{ClipboardEvent, ClipboardType, Watcher};

pub struct DataControl(std::sync::mpsc::Sender<Put>);

pub fn open(copies: mpsc::UnboundedSender<Copied>) -> Option<DataControl> {
    let watcher = Watcher::new(ClipboardType::Regular, Seat::Unspecified).ok()?;
    std::thread::spawn(move || {
        let mut watcher = Some(watcher);
        loop {
            if let Some(w) = watcher.take() { watch(w, &copies) }
            if copies.is_closed() { return }
            // The compositor restarted, perhaps.
            std::thread::sleep(Duration::from_secs(3));
            watcher = Watcher::new(ClipboardType::Regular, Seat::Unspecified).ok();
        }
    });
    let (tx, rx) = std::sync::mpsc::channel::<Put>();
    std::thread::spawn(move || for p in rx {
        let mut all: Vec<MimeSource> = p.types.into_iter().map(|(t, d)| MimeSource { mime_type: if t.starts_with("text/") { MimeType::Text } else { MimeType::Specific(t) }, source: Source::Bytes(d.into()) }).collect();
        // Programs that take the first type they see would paste our mark instead of a picture; those are recognised by their content.
        if all.iter().any(|s| matches!(s.mime_type, MimeType::Text)) { all.push(MimeSource { mime_type: MimeType::Specific(OWN.into()), source: Source::Bytes((*b"1").into()) }) }
        let mut o = Options::new();
        o.sensitive(p.secret);
        // Serves from a thread of its own until something else is copied.
        if let Err(e) = copy::copy_multi(o, all) { eprintln!("clipboard: {e}") }
    });
    Some(DataControl(tx))
}

impl Backend for DataControl { fn put(&self, p: Put) { let _ = self.0.send(p); } }

/// All of it, unless the program that copied it stops answering: nobody else's copies would get through then.
fn read(mut pipe: impl Read + AsRawFd) -> Option<Vec<u8>> {
    let (mut data, mut buffer) = (vec![], vec![0; 1 << 16]);
    loop {
        let mut fd = libc::pollfd { fd: pipe.as_raw_fd(), events: libc::POLLIN, revents: 0 };
        // SAFETY: one valid entry for the time of the call.
        if unsafe { libc::poll(&mut fd, 1, 5_000) } <= 0 { return None }
        match pipe.read(&mut buffer) { Ok(0) => return Some(data), Ok(n) => data.extend_from_slice(&buffer[..n]), Err(_) => return None }
        if data.len() as u64 > MAX_CLIP { return None }
    }
}

fn watch(mut w: Watcher, copies: &mpsc::UnboundedSender<Copied>) {
    let mut first = true;
    loop {
        match w.next_event() {
            Ok(Some(ClipboardEvent::Changed { mime_types, mut offer, .. })) => {
                // What is there at the start is no new copy.
                if std::mem::take(&mut first) || mime_types.iter().any(|t| t == OWN) { continue }
                let Some((kind, mime)) = choose(&mime_types) else { continue };
                let secret = mime_types.iter().any(|t| t == crate::board::SECRET);
                std::thread::sleep(SETTLE / 3);
                let Ok(pipe) = offer.receive(mime) else { continue };
                let Some(data) = read(pipe) else { continue };
                if let Some(c) = made(kind, mime, data, secret) { if copies.send(c).is_err() { return } }
            }
            Ok(Some(_)) => first = false,
            Ok(None) | Err(_) => return,
        }
    }
}
