//! Files between two devices (v1 §7): one task per file, so that slow disks hold up nothing else. The node passes messages on.

use crate::conn::{Out, Wire};
use std::collections::HashMap;
use std::io::{self, SeekFrom};
use std::path::{Path, PathBuf};
use syncliko_protocol::clip::hex;
use syncliko_protocol::crypto::{Key, b64, random};
use syncliko_protocol::messages::{At, FileCancel, FileEnd, FileOffer, Id, Message};
use tokio::fs::File;
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};
use tokio::sync::mpsc;

const WINDOW: u64 = 2 * 1_048_576;
const CHUNK: usize = 262_144;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FileState { Waiting, /** From a limited device: needs an OK. */ Asking, Moving, Done(Option<PathBuf>), Failed(String) }

#[derive(Clone, Debug)]
pub struct Transfer { pub id: String, pub peer: Key, pub name: String, pub size: Option<u64>, pub bytes: u64, pub sending: bool, pub state: FileState, /** What is sent. */ pub source: Option<PathBuf> }

type Report = mpsc::UnboundedSender<Transfer>;

struct Sending { transfer: Transfer, path: PathBuf, mime: String, task: Option<mpsc::UnboundedSender<Message>> }

/// The files to and from one device. They outlive its connections.
pub struct Files { peer: Key, folder: PathBuf, report: Report, queue: Vec<Sending>, incoming: HashMap<String, mpsc::UnboundedSender<ToReceiver>>, held: HashMap<String, FileOffer>, finished: Vec<String>, /** Given up here while the sender was away: it will offer them again. */ refused: Vec<String>, /** Allowed here while the sender was away. */ allowed: Vec<String> }

enum ToReceiver { Offer(mpsc::UnboundedSender<Out>), Message(Message), Cancel }

pub fn new_id() -> String { b64(random::<16>()) }

/// A name from another device as a file name here: no path, nothing a system would act on.
pub fn safe_name(name: &str) -> String {
    let mut out: String = name.chars().map(|c| if c.is_control() || r#"/\<>:"|?*"#.contains(c) { '_' } else { c }).collect();
    out = out.trim_start_matches(['.', ' ']).trim_end_matches(['.', ' ']).to_owned();
    if out.len() > 200 {
        let (stem, ext) = match out.rsplit_once('.') { Some((s, e)) if !s.is_empty() && e.len() <= 20 => (s.to_owned(), format!(".{e}")), _ => (out.clone(), String::new()) };
        let mut stem = stem;
        while stem.len() + ext.len() > 200 { stem.pop(); }
        out = stem + &ext;
    }
    let stem = out.split('.').next().unwrap_or("").to_ascii_uppercase();
    let device = ["CON", "PRN", "AUX", "NUL"].contains(&stem.as_str()) || (stem.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")) && stem.as_bytes()[3].is_ascii_digit());
    if out.is_empty() { "file".into() } else if device { format!("_{out}") } else { out }
}

impl Files {
    pub fn new(peer: Key, folder: PathBuf, report: Report) -> Files { Files { peer, folder, report, queue: vec![], incoming: HashMap::new(), held: HashMap::new(), finished: vec![], refused: vec![], allowed: vec![] } }

    pub fn send(&mut self, path: PathBuf, id: String, wire: Option<&Wire>) -> String {
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "file".into());
        let transfer = Transfer { id: id.clone(), peer: self.peer, name, size: std::fs::metadata(&path).ok().map(|m| m.len()), bytes: 0, sending: true, state: FileState::Waiting, source: Some(path.clone()) };
        let _ = self.report.send(transfer.clone());
        self.queue.push(Sending { transfer, path, mime: "application/octet-stream".into(), task: None });
        if let Some(w) = wire { self.next(w) }
        id
    }

    /// Offers the first file in the queue, unless one is on its way.
    fn next(&mut self, wire: &Wire) {
        let Some(s) = self.queue.first_mut().filter(|s| s.task.as_ref().is_none_or(|t| t.is_closed())) else { return };
        let (tx, rx) = mpsc::unbounded_channel();
        s.task = Some(tx);
        wire.send(Message::FileOffer(FileOffer { id: s.transfer.id.clone(), mime: s.mime.clone(), name: s.transfer.name.clone(), size: s.transfer.size }));
        tokio::spawn(send_file(s.transfer.clone(), s.path.clone(), rx, wire.files.clone(), wire.control.clone(), self.report.clone()));
    }

    pub fn attached(&mut self, wire: &Wire) { for s in &mut self.queue { s.task = None } self.next(wire) }
    pub fn detached(&mut self) { for s in &mut self.queue { s.task = None } }

    /// A transfer ended, as its task reports. The next one may go.
    pub fn ended(&mut self, t: &Transfer, wire: Option<&Wire>) {
        if t.sending { self.queue.retain(|s| s.transfer.id != t.id); if let Some(w) = wire { self.next(w) } }
        else { self.incoming.remove(&t.id); if matches!(t.state, FileState::Done(_)) { self.finished.push(t.id.clone()); if self.finished.len() > 64 { self.finished.remove(0); } }
            // The connection may have changed at the last moment, and the sender offered the file again to a task that was done.
            if let Some(w) = wire { w.send(if matches!(t.state, FileState::Done(_)) { Message::FileDone(Id { id: t.id.clone() }) } else { cancel(&t.id, "failed") }) } }
    }

    /// The device isn't one of ours any more.
    pub fn close(&mut self) {
        for s in self.queue.drain(..) { let _ = self.report.send(Transfer { state: FileState::Failed("cancelled".into()), ..s.transfer }); }
        for (id, o) in self.held.drain() { let _ = self.report.send(Transfer { id, peer: self.peer, name: safe_name(&o.name), size: o.size, bytes: 0, sending: false, state: FileState::Failed("cancelled".into()), source: None }); }
        for (_, r) in self.incoming.drain() { let _ = r.send(ToReceiver::Cancel); }
    }

    pub fn cancel(&mut self, id: &str, wire: Option<&Wire>) {
        let asked = self.held.remove(id);
        if let Some(o) = &asked { let _ = self.report.send(Transfer { id: id.into(), peer: self.peer, name: safe_name(&o.name), size: o.size, bytes: 0, sending: false, state: FileState::Failed("cancelled".into()), source: None }); }
        let mut stopped = asked.is_some();
        if stopped || self.incoming.contains_key(id) { self.refused.push(id.to_owned()); if self.refused.len() > 64 { self.refused.remove(0); } }
        if let Some(i) = self.queue.iter().position(|s| s.transfer.id == id) {
            let mut t = self.queue.remove(i).transfer;
            t.state = FileState::Failed("cancelled".into());
            let _ = self.report.send(t);
            stopped = true;
        }
        if let Some(r) = self.incoming.remove(id) { let _ = r.send(ToReceiver::Cancel); stopped = true }
        if let (true, Some(w)) = (stopped, wire) { w.send(cancel(id, "cancelled")); self.next(w) }
    }

    /// `trusted`: files may come without asking.
    pub fn received(&mut self, m: Message, wire: &Wire, trusted: bool) {
        match m {
            Message::FileOffer(o) => {
                if self.finished.contains(&o.id) { return wire.send(Message::FileDone(Id { id: o.id })) }
                if self.refused.contains(&o.id) { return wire.send(cancel(&o.id, "cancelled")) }
                if o.id.len() > 64 || self.incoming.len() >= 4 && !self.incoming.contains_key(&o.id) { return wire.send(cancel(&o.id, "failed")) }
                if trusted || self.incoming.contains_key(&o.id) || self.allowed.contains(&o.id) { self.accept(o, wire) } else {
                    if self.held.len() >= 16 && !self.held.contains_key(&o.id) { return wire.send(cancel(&o.id, "failed")) }
                    // Offered again on every connection; the user is asked once.
                    if self.held.insert(o.id.clone(), o.clone()).is_some() { return }
                    let _ = self.report.send(Transfer { id: o.id.clone(), peer: self.peer, name: safe_name(&o.name), size: o.size, bytes: 0, sending: false, state: FileState::Asking, source: None });
                }
            }
            Message::FileAccept(At { ref id, .. }) | Message::FileProgress(At { ref id, .. }) | Message::FileDone(Id { ref id }) => {
                if let Some(t) = self.queue.iter().find(|s| s.transfer.id == *id).and_then(|s| s.task.as_ref()) { let _ = t.send(m); }
            }
            Message::FileCancel(ref c) => {
                if let Some(t) = self.queue.iter().find(|s| s.transfer.id == c.id).and_then(|s| s.task.as_ref()) { let _ = t.send(m); }
                else if let Some(r) = self.incoming.get(&c.id) { let _ = r.send(ToReceiver::Message(m)); }
                else if let Some(o) = self.held.remove(&c.id) { let _ = self.report.send(Transfer { id: o.id, peer: self.peer, name: safe_name(&o.name), size: o.size, bytes: 0, sending: false, state: FileState::Failed("cancelled".into()), source: None }); }
            }
            Message::FileChunk(At { ref id, .. }, _) | Message::FileEnd(FileEnd { ref id, .. }) => { if let Some(r) = self.incoming.get(id) { let _ = r.send(ToReceiver::Message(m)); } }
            _ => {}
        }
    }

    pub fn allow(&mut self, id: &str, wire: Option<&Wire>) {
        let Some(o) = self.held.remove(id) else { return };
        // While it is away the yes is remembered.
        match wire { Some(w) => self.accept(o, w), None => { self.allowed.push(o.id); if self.allowed.len() > 64 { self.allowed.remove(0); } } }
    }

    fn accept(&mut self, o: FileOffer, wire: &Wire) {
        let r = self.incoming.entry(o.id.clone()).or_insert_with(|| {
            let (tx, rx) = mpsc::unbounded_channel();
            let t = Transfer { id: o.id.clone(), peer: self.peer, name: safe_name(&o.name), size: o.size, bytes: 0, sending: false, state: FileState::Moving, source: None };
            tokio::spawn(receive_file(t, self.folder.clone(), rx, self.report.clone()));
            tx
        });
        let _ = r.send(ToReceiver::Offer(wire.control.clone()));
    }
}

/// Why the other side gave up. Only what we know: the word reaches notifications and terminals.
fn why(reason: &str) -> io::Error { io::Error::other(if matches!(reason, "cancelled" | "noSpace" | "interrupted" | "changed" | "unreadable") { reason } else { "failed" }) }

fn cancel(id: &str, reason: &str) -> Message { Message::FileCancel(FileCancel { id: id.into(), reason: reason.into() }) }

async fn send_file(mut t: Transfer, path: PathBuf, mut from_peer: mpsc::UnboundedReceiver<Message>, out: mpsc::Sender<Message>, control: mpsc::UnboundedSender<Out>, report: Report) {
    let result: io::Result<bool> = async {
        let mut offset = loop {
            match from_peer.recv().await {
                Some(Message::FileAccept(a)) => break a.offset,
                Some(Message::FileDone(_)) => return Ok(true),
                Some(Message::FileCancel(c)) => return Err(why(&c.reason)),
                Some(_) => {}
                None => return Ok(false),
            }
        };
        let mut f = File::open(&path).await?;
        let size = f.metadata().await?.len();
        if offset > size { return Err(io::Error::other("failed")) }
        let mut hash = aws_hash();
        let mut buffer = vec![0; CHUNK];
        let mut at = 0;
        while at < offset { let n = f.read(&mut buffer[..CHUNK.min((offset - at) as usize)]).await?; if n == 0 { return Err(io::Error::other("the file changed")) } hash.update(&buffer[..n]); at += n as u64 }
        let mut confirmed = offset;
        (t.state, t.bytes) = (FileState::Moving, offset);
        let _ = report.send(t.clone());
        let mut ended = false;
        loop {
            while !ended && offset - confirmed < WINDOW {
                let n = f.read(&mut buffer).await?;
                let m = if n == 0 { ended = true; Message::FileEnd(FileEnd { id: t.id.clone(), sha256: hex(hash.clone().finish().as_ref()), size: offset }) }
                    else { hash.update(&buffer[..n]); offset += n as u64; Message::FileChunk(At { id: t.id.clone(), offset: offset - n as u64 }, buffer[..n].to_vec()) };
                if out.send(m).await.is_err() { return Ok(false) }
            }
            match from_peer.recv().await {
                Some(Message::FileProgress(p)) => { confirmed = p.offset.clamp(confirmed, offset); t.bytes = confirmed; let _ = report.send(t.clone()); }
                Some(Message::FileDone(_)) => return Ok(true),
                Some(Message::FileCancel(c)) => return Err(why(&c.reason)),
                Some(_) => {}
                None => return Ok(false), // disconnected: offered again on the next connection
            }
        }
    }.await;
    match result {
        Ok(false) => return,
        Ok(true) => { t.bytes = t.size.unwrap_or(t.bytes); t.state = FileState::Done(None) }
        Err(e) => { let _ = control.send(Out::Message(cancel(&t.id, "failed"))); t.state = FileState::Failed(e.to_string()) }
    }
    let _ = report.send(t);
}

#[derive(Clone)]
struct Hash256(aws_lc_rs::digest::Context);
fn aws_hash() -> Hash256 { Hash256(aws_lc_rs::digest::Context::new(&aws_lc_rs::digest::SHA256)) }
impl Hash256 { fn update(&mut self, b: &[u8]) { self.0.update(b) } fn finish(self) -> aws_lc_rs::digest::Digest { self.0.finish() } }

async fn receive_file(mut t: Transfer, folder: PathBuf, mut rx: mpsc::UnboundedReceiver<ToReceiver>, report: Report) {
    let temporary = folder.join(format!(".syncliko-{}", t.id.chars().filter(char::is_ascii_alphanumeric).collect::<String>()));
    let mut wire: Option<mpsc::UnboundedSender<Out>> = None;
    let result: io::Result<PathBuf> = async {
        tokio::fs::create_dir_all(&folder).await?;
        let mut f = File::create(&temporary).await?;
        let mut hash = aws_hash();
        loop {
            // A sender that doesn't come back within a day has given up.
            let m = tokio::time::timeout(std::time::Duration::from_secs(86_400), rx.recv()).await.map_err(|_| io::Error::other("interrupted"))?;
            match m {
                Some(ToReceiver::Offer(w)) => {
                    f.seek(SeekFrom::Start(t.bytes)).await?;
                    let _ = w.send(Out::Message(Message::FileAccept(At { id: t.id.clone(), offset: t.bytes })));
                    wire = Some(w);
                    let _ = report.send(t.clone());
                }
                Some(ToReceiver::Message(Message::FileChunk(at, data))) => {
                    // A piece from before a reconnect; what's missing comes again.
                    if at.offset != t.bytes { continue }
                    if t.size.is_some_and(|s| t.bytes + data.len() as u64 > s) { return Err(io::Error::other("failed")) }
                    f.write_all(&data).await?;
                    hash.update(&data);
                    t.bytes += data.len() as u64;
                    if let Some(w) = &wire { let _ = w.send(Out::Message(Message::FileProgress(At { id: t.id.clone(), offset: t.bytes }))); }
                    let _ = report.send(t.clone());
                }
                Some(ToReceiver::Message(Message::FileEnd(e))) => {
                    f.flush().await?;
                    f.sync_all().await?;
                    if e.size != t.bytes || e.sha256 != hex(hash.finish().as_ref()) { return Err(io::Error::other("the file arrived damaged")) }
                    return place(&temporary, &folder, &t.name).await;
                }
                Some(ToReceiver::Message(Message::FileCancel(c))) => return Err(why(&c.reason)),
                Some(ToReceiver::Message(_)) => {}
                Some(ToReceiver::Cancel) | None => return Err(io::Error::other("cancelled")),
            }
        }
    }.await;
    t.state = match result {
        Ok(path) => { if let Some(w) = &wire { let _ = w.send(Out::Message(Message::FileDone(Id { id: t.id.clone() }))); } FileState::Done(Some(path)) }
        Err(e) => {
            let _ = tokio::fs::remove_file(&temporary).await;
            // Failed before the offer was even looked at, for instance for want of a folder.
            if wire.is_none() { if let Some(ToReceiver::Offer(w)) = rx.recv().await { wire = Some(w) } }
            let reason = if e.kind() == io::ErrorKind::StorageFull { "noSpace" } else { "failed" };
            if let Some(w) = &wire { let _ = w.send(Out::Message(cancel(&t.id, reason))); }
            FileState::Failed(e.to_string())
        }
    };
    let _ = report.send(t);
}

/// Moves a finished file to its place as "name 2.ext" if the name is taken, never over another one.
async fn place(temporary: &Path, folder: &Path, name: &str) -> io::Result<PathBuf> {
    let (stem, ext) = match name.rsplit_once('.') { Some((s, e)) if !s.is_empty() => (s, format!(".{e}")), _ => (name, String::new()) };
    for n in 1.. {
        let to = folder.join(if n == 1 { name.to_owned() } else { format!("{stem} {n}{ext}") });
        match tokio::fs::OpenOptions::new().write(true).create_new(true).open(&to).await {
            Ok(_) => { tokio::fs::rename(temporary, &to).await?; return Ok(to) }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
            Err(e) => return Err(e),
        }
    }
    unreachable!()
}

#[cfg(test)]
mod tests {
    use super::safe_name;
    #[test]
    fn names_from_elsewhere() {
        assert_eq!(safe_name("../../etc/passwd"), "_.._etc_passwd");
        assert_eq!(safe_name(".bashrc"), "bashrc");
        assert_eq!(safe_name("a\u{1b}[31m:b?.txt"), "a_[31m_b_.txt");
        assert_eq!(safe_name("CON.txt"), "_CON.txt");
        assert_eq!(safe_name("  "), "file");
        let long = safe_name(&("ж".repeat(300) + ".pdf"));
        assert!(long.len() <= 200 && long.ends_with("ж.pdf"));
    }
}
