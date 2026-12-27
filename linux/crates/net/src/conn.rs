//! One connection: a task that reads frames, and one that writes them with small messages first, then clips, then files.

use crate::tls::Secured;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use syncliko_protocol::clip::ClipHeader;
use syncliko_protocol::crypto::Key;
use syncliko_protocol::frame::{Frame, PREFIX, lengths};
use syncliko_protocol::messages::{BadFrame, Message};
use tokio::io::{AsyncReadExt, AsyncWriteExt, BufReader, BufWriter};
use tokio::sync::mpsc;

pub type ConnId = u64;

pub enum Incoming { Message(Message), /** The header as it was sent, for pairing. */ Raw(Message, Vec<u8>), Closed(String) }

pub enum Out { Message(Message), /** A clip whose `age` is filled in when it's written: `running` time of the copy. */ Clip(ClipHeader, Arc<Vec<u8>>, u64), Close }

pub struct Wire { pub control: mpsc::UnboundedSender<Out>, pub clips: mpsc::Sender<Message>, pub files: mpsc::Sender<Message>, pub heard: Arc<AtomicU64> }

impl Wire {
    pub fn send(&self, m: Message) { let _ = self.control.send(Out::Message(m)); }
    pub fn close(&self) { let _ = self.control.send(Out::Close); }
}

pub fn run(id: ConnId, s: Secured, to_node: mpsc::Sender<(ConnId, Incoming)>) -> (Wire, Key, Vec<u8>) {
    let (control, mut control_rx) = mpsc::unbounded_channel::<Out>();
    let (clips, mut clips_rx) = mpsc::channel::<Message>(2);
    let (files, mut files_rx) = mpsc::channel::<Message>(2);
    let heard = Arc::new(AtomicU64::new(crate::sys::running()));
    let (read, write) = tokio::io::split(s.stream);
    let (node, last) = (to_node.clone(), heard.clone());
    // Answers of the reader itself. Who asks a lot and never reads is cut off.
    let (reply, mut reply_rx) = mpsc::channel::<Message>(256);
    let reader = tokio::spawn(async move {
        let mut read = BufReader::with_capacity(64 * 1024, read);
        let why = loop {
            let mut prefix = [0; PREFIX];
            if let Err(e) = read.read_exact(&mut prefix).await { break e.to_string() }
            let Ok((h, p)) = lengths(&prefix) else { break "frame too large".into() };
            let mut frame = Frame { kind: prefix[0], header: vec![0; h], payload: vec![] };
            if let Err(e) = read.read_exact(&mut frame.header).await { break e.to_string() }
            // Grows as data arrives: the length is only a claim.
            let mut left = p;
            while left > 0 {
                let at = frame.payload.len();
                let n = left.min(64 * 1024);
                frame.payload.resize(at + n, 0);
                if read.read_exact(&mut frame.payload[at..]).await.is_err() { break }
                last.store(crate::sys::running(), Ordering::Relaxed);
                left -= n;
            }
            if left > 0 { break "cut off".into() }
            last.store(crate::sys::running(), Ordering::Relaxed);
            let raw = matches!(frame.kind, 0x04 | 0x05).then(|| frame.header.clone());
            let m = match Message::decode(frame) {
                Ok(Message::Ping(p)) => { if reply.try_send(Message::Pong(p)).is_err() { break "doesn't read".into() } continue }
                Ok(m) => match raw { Some(raw) => Incoming::Raw(m, raw), None => Incoming::Message(m) },
                Err(BadFrame::UnknownType(k)) => { if reply.try_send(Message::error("unknownType", format!("0x{k:02x}"))).is_err() { break "doesn't read".into() } continue }
                Err(BadFrame::Header(k)) => { if reply.try_send(Message::error("badFrame", format!("0x{k:02x}"))).is_err() { break "doesn't read".into() } continue }
            };
            if node.send((id, m)).await.is_err() { return }
        };
        let _ = node.send((id, Incoming::Closed(why))).await;
    });
    tokio::spawn(async move {
        let mut write = BufWriter::with_capacity(64 * 1024, write);
        let why = loop {
            let next = tokio::select! {
                biased;
                m = control_rx.recv() => match m { Some(Out::Close) | None => break None, Some(o) => o },
                Some(m) = reply_rx.recv() => Out::Message(m),
                Some(m) = clips_rx.recv() => Out::Message(m),
                Some(m) = files_rx.recv() => Out::Message(m),
            };
            let m = match next {
                Out::Message(m) => m,
                Out::Clip(mut h, content, at) => { h.age = crate::sys::running().saturating_sub(at); let p = if content.len() <= syncliko_protocol::CHUNK { content.to_vec() } else { vec![] }; Message::Clip(h, p) }
                Out::Close => break None,
            };
            let bytes = m.encode().encode();
            let written = async { write.write_all(&bytes).await?; if control_rx.is_empty() { write.flush().await } else { Ok(()) } };
            match tokio::time::timeout(std::time::Duration::from_secs(30), written).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => break Some(e.to_string()),
                Err(_) => break Some("the connection hangs".into()),
            }
        };
        let _ = tokio::time::timeout(std::time::Duration::from_secs(1), async { let _ = write.flush().await; let _ = write.shutdown().await; }).await;
        // The peer may still be sending; nobody listens any more.
        reader.abort();
        let _ = to_node.send((id, Incoming::Closed(why.unwrap_or_else(|| "closed here".into())))).await;
    });
    (Wire { control, clips, files, heard }, s.peer, s.spki)
}
