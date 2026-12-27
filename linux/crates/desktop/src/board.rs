//! The clipboard, by whichever way this desktop lets a program without a window reach it.

use crate::{data_control, x11};
use std::collections::VecDeque;
use std::io::Cursor;
use std::time::{Duration, Instant};
use syncliko_protocol::MAX_CLIP;
use syncliko_protocol::clip::echo_hash;
use tokio::sync::mpsc;

/// Something an app copied.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Copied { pub kind: &'static str, pub mime: String, pub data: Vec<u8>, pub secret: bool }

/// Something for the clipboard: the same content in one or more types, best first.
#[derive(Clone, Debug)]
pub struct Put { pub types: Vec<(String, Vec<u8>)>, pub secret: bool }

/// Marks what we wrote ourselves.
pub const OWN: &str = "application/x-syncliko";
pub const SECRET: &str = "x-kde-passwordManagerHint";
pub const TEXT: [&str; 3] = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain"];
/// Apps announce a change several times, and bridges to other clipboards rewrite it at once.
pub const SETTLE: Duration = Duration::from_millis(300);

pub trait Backend: Send { fn put(&self, p: Put); }

pub struct Board { backend: Box<dyn Backend>, pub name: &'static str }

impl Board {
    /// `copies` gets what apps copy from now on. None: this desktop doesn't let us.
    pub fn open(copies: mpsc::UnboundedSender<Copied>) -> Option<Board> {
        let set = |v: &str| std::env::var_os(v).is_some_and(|v| !v.is_empty());
        if set("WAYLAND_DISPLAY") {
            if let Some(b) = data_control::open(copies.clone()) { return Some(Board { backend: Box::new(b), name: "data-control" }) }
            // Only Mutter and its relative Muffin pass the clipboard on to X11 programs that aren't in front. Elsewhere changes would
            // be noticed but couldn't be read.
            let desktop = std::env::var("XDG_CURRENT_DESKTOP").unwrap_or_default().to_lowercase();
            if !["gnome", "cinnamon", "unity", "budgie", "pantheon"].iter().any(|d| desktop.contains(d)) { return None }
        }
        if set("DISPLAY") { return x11::open(copies).map(|b| Board { backend: Box::new(b), name: "X11" }) }
        None
    }

    pub fn put(&self, p: Put) { self.backend.put(p) }
}

/// Which of the offered types to read: text, unless the copy really is an image.
pub fn choose(types: &[String]) -> Option<(&'static str, &str)> {
    let is_image = |t: &str| t == "image/png" || t == "image/jpeg";
    let first = types.iter().find(|t| t.contains('/') || TEXT.contains(&t.as_str()));
    let text = TEXT.iter().find_map(|w| types.iter().find(|t| t.eq_ignore_ascii_case(w)));
    let image = types.iter().find(|t| *t == "image/png").or_else(|| types.iter().find(|t| *t == "image/jpeg"));
    // Copied files come with their names as text; the files themselves are sent on purpose, not by copying.
    if types.iter().any(|t| t == "x-special/gnome-copied-files" || t == "application/x-kde-cutselection") && image.is_none() { return None }
    match (text, image) {
        (_, Some(i)) if first.is_some_and(|f| is_image(f)) || text.is_none() => Some(("image", i)),
        (Some(t), _) => Some(("text", t)),
        _ => None,
    }
}

pub fn made(kind: &'static str, mime: &str, data: Vec<u8>, secret: bool) -> Option<Copied> {
    if data.is_empty() || data.len() as u64 > MAX_CLIP { return None }
    if kind == "text" && std::str::from_utf8(&data).is_err() { return None }
    Some(Copied { kind, mime: if kind == "text" { TEXT[0].into() } else { mime.into() }, data, secret })
}

/// A clip as this desktop's apps want it. They paste images as PNG only.
pub fn put_of(kind: &str, mime: &str, data: Vec<u8>, secret: bool) -> Option<Put> {
    let types = if kind != "image" { vec![(TEXT[0].to_owned(), data)] } else if mime == "image/png" { vec![(mime.to_owned(), data)] } else {
        let picture = image::load_from_memory(&data).ok()?;
        let mut png = Cursor::new(vec![]);
        picture.write_to(&mut png, image::ImageFormat::Png).ok()?;
        vec![("image/png".to_owned(), png.into_inner()), (mime.to_owned(), data)]
    };
    Some(Put { types, secret })
}

/// Recognises our own clips when another bridge (a virtual machine, a remote desktop) brings them back, and stops if two bridges
/// throw one copy back and forth. Only what was there last can come back: whoever copies one thing, another, and the first again means it.
#[derive(Default)]
pub struct Echo { known: VecDeque<([u8; 32], Instant)>, bounces: VecDeque<Instant>, pub stopped_until: Option<Instant> }

#[derive(Debug, PartialEq, Eq)]
pub enum Verdict { New, Echo, /** Automatic sending stops for a minute. */ Storm }

impl Echo {
    /// Something goes on the clipboard, in one form or in several: a picture may come back as PNG or as JPEG.
    pub fn received<'a>(&mut self, forms: impl IntoIterator<Item = (&'a str, &'a [u8])>) { self.known = forms.into_iter().map(|(k, d)| (echo_hash(k, d), Instant::now())).collect() }

    pub fn check(&mut self, c: &Copied) -> Verdict {
        let (hash, now) = (echo_hash(c.kind, &c.data), Instant::now());
        if self.stopped_until.is_some_and(|t| now < t) { return Verdict::Echo }
        if !self.known.iter().any(|(h, at)| *h == hash && now - *at < Duration::from_secs(15)) { self.known = VecDeque::from([(hash, now)]); return Verdict::New }
        self.bounces.push_back(now);
        while self.bounces.front().is_some_and(|t| now - *t > Duration::from_secs(10)) { self.bounces.pop_front(); }
        if self.bounces.len() < 6 { return Verdict::Echo }
        (self.stopped_until, self.bounces) = (Some(now + Duration::from_secs(60)), VecDeque::new());
        Verdict::Storm
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn t(all: &[&str]) -> Vec<String> { all.iter().map(|s| s.to_string()).collect() }

    #[test]
    fn chooses_what_was_meant() {
        assert_eq!(choose(&t(&["TARGETS", "text/html", "UTF8_STRING", "image/png"])), Some(("text", "UTF8_STRING")));
        assert_eq!(choose(&t(&["TARGETS", "image/png", "text/plain"])), Some(("image", "image/png")));
        assert_eq!(choose(&t(&["image/jpeg"])), Some(("image", "image/jpeg")));
        assert_eq!(choose(&t(&["x-special/gnome-copied-files", "text/uri-list", "text/plain"])), None);
        assert_eq!(choose(&t(&["application/x-something"])), None);
    }

    #[test]
    fn notices_echoes_and_storms() {
        let mut e = Echo::default();
        e.received([("text", &b"one\ntwo\n"[..])]);
        let again = |s: &str| made("text", "", s.as_bytes().to_vec(), false).unwrap();
        assert_eq!(e.check(&again("one\r\ntwo")), Verdict::Echo);
        assert_eq!(e.check(&again("three")), Verdict::New);
        // Something else in between, and it is meant
        assert_eq!(e.check(&again("four")), Verdict::New);
        assert_eq!(e.check(&again("three")), Verdict::New);
        e.received([("text", &b"from the phone"[..])]);
        assert_eq!(e.check(&again("three")), Verdict::New);
        let all: Vec<_> = (0..6).map(|_| e.check(&again("three"))).collect();
        assert_eq!(all.iter().filter(|v| **v == Verdict::Storm).count(), 1);
    }

    #[test]
    fn jpeg_is_offered_as_png_too() {
        let mut jpeg = Cursor::new(vec![]);
        image::DynamicImage::new_rgb8(8, 8).write_to(&mut jpeg, image::ImageFormat::Jpeg).unwrap();
        let p = put_of("image", "image/jpeg", jpeg.into_inner(), false).unwrap();
        assert_eq!(p.types.iter().map(|t| t.0.as_str()).collect::<Vec<_>>(), ["image/png", "image/jpeg"]);
    }
}
