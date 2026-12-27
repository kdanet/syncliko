//! Recent: what was copied lately, here and on the other devices. `recent/index.json` and one file per content in the folder of the service, which only
//! its owner can look into: passwords are in there, too. The same as windows/src/Syncliko.Agent/Service/Recent.cs, by the rules of the Mac.

use serde::{Deserialize, Serialize};
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use syncliko_net::store::write_private;
use syncliko_protocol::clip::hex;
use syncliko_protocol::crypto::sha256;
use unicode_normalization::{UnicodeNormalization, char::is_combining_mark};

/// How many clips are kept besides the pinned ones.
pub const LIMITS: [usize; 3] = [0, 30, 100];
/// How long something deleted can be brought back.
pub const UNDO: Duration = Duration::from_secs(10);
/// Characters of a text that the index has, on one line.
const PREVIEW: usize = 400;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    /// SHA-256 of the content, and the name of its file.
    pub id: String,
    /// `text`, `url` or `image`.
    pub kind: String,
    pub mime: String,
    pub secret: bool,
    pub size: u64,
    /// ms since 1970.
    pub at: i64,
    /// Copied here; otherwise it came from `peer`.
    pub sent: bool,
    /// Whom it came from or went to. None: it was copied here and nobody was there.
    #[serde(default, skip_serializing_if = "Option::is_none")] pub peer: Option<String>,
    #[serde(default)] pub pinned: bool,
    #[serde(default)] pub preview: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub limit: usize,
    /// Secrets show as "Password or code" until they are revealed.
    pub hides: bool,
    /// The keys for quick paste: "Ctrl+Alt+V", for example, empty for none, or "auto" until somebody has chosen.
    pub shortcut: String,
}

impl Default for Settings { fn default() -> Settings { Settings { limit: 30, hides: true, shortcut: "auto".into() } } }

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct Saved { #[serde(flatten)] settings: Settings, clips: Vec<Entry> }

struct Removed { clips: Vec<Entry>, /** The limit before it was lowered. */ limit: Option<usize>, at: Instant }

pub struct Recent { folder: PathBuf, pub settings: Settings, clips: Vec<Entry>, removed: Option<Removed> }

fn is_name(id: &str) -> bool { id.len() == 64 && id.bytes().all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f')) }

fn one_line(text: &str, most: usize) -> String { text.split_whitespace().flat_map(|w| [" ", w]).skip(1).flat_map(str::chars).take(most).collect() }

fn preview(content: &[u8]) -> String {
    let part = &content[..content.len().min(PREVIEW * 8)];
    // A cut in the middle of a character isn't one.
    let text = match std::str::from_utf8(part) { Ok(t) => t, Err(e) => std::str::from_utf8(&part[..e.valid_up_to()]).unwrap_or("") };
    one_line(text, PREVIEW)
}

/// Without case and accents, so that "елка" finds "Ёлка".
fn folded(c: char) -> impl Iterator<Item = char> { std::iter::once(c).nfd().filter(|c| !is_combining_mark(*c)).flat_map(char::to_lowercase) }
fn fold(text: &str) -> String { text.chars().flat_map(folded).collect() }

/// The words around the first place that has `needle`, which is folded already. In a text on one line: a line may end within what is looked for.
fn excerpt(text: &str, needle: &str) -> Option<String> {
    let at = fold(text).find(needle)?;
    let mut length = 0;
    let start = text.char_indices().find(|(_, c)| { length += folded(*c).map(char::len_utf8).sum::<usize>(); length > at }).map_or(0, |(i, _)| i);
    let from = text[..start].char_indices().rev().take(20).last().map_or(start, |(i, _)| i);
    Some(format!("{}{}", if from == 0 { "" } else { "…" }, text[from..].chars().take(220).collect::<String>()))
}

impl Recent {
    /// What can't be read is left out: Recent isn't worth stopping for.
    pub fn open(state: &Path) -> Recent {
        let folder = state.join("recent");
        let saved: Saved = std::fs::read(folder.join("index.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
        let clips = saved.clips.into_iter().filter(|e| is_name(&e.id) && std::fs::metadata(folder.join(&e.id)).is_ok_and(|m| m.len() == e.size)).collect();
        let r = Recent { folder, settings: saved.settings, clips, removed: None };
        r.sweep();
        r
    }

    /// Where its content is.
    pub fn file(&self, e: &Entry) -> PathBuf { self.folder.join(&e.id) }
    pub fn removed(&self) -> usize { self.removed.as_ref().filter(|r| r.at.elapsed() < UNDO).map_or(0, |r| r.clips.len()) }
    pub fn find(&self, id: &str) -> Option<&Entry> { self.clips.iter().find(|e| e.id == id) }

    /// Pinned ones first, the newest first in each group.
    pub fn list(&self) -> Vec<Entry> { let (mut all, rest): (Vec<_>, Vec<_>) = self.clips.iter().cloned().partition(|e| e.pinned); all.extend(rest); all }

    /// Its content; None if somebody has changed or removed the file.
    pub fn read(&self, id: &str) -> Option<(Entry, Vec<u8>)> {
        let e = self.find(id)?;
        let content = std::fs::read(self.file(e)).ok()?;
        (hex(&sha256(&[&content])) == e.id).then(|| (e.clone(), content))
    }

    /// Something was copied. The same content again only moves up, and stays pinned.
    #[allow(clippy::too_many_arguments)]
    pub fn add(&mut self, kind: &str, mime: &str, secret: bool, content: &[u8], at: i64, sent: bool, peer: Option<String>) -> io::Result<()> {
        let id = hex(&sha256(&[content]));
        let old = self.find(&id).cloned();
        let pinned = old.as_ref().is_some_and(|o| o.pinned);
        if self.settings.limit == 0 && !pinned || old.as_ref().is_some_and(|o| o.at > at) { return Ok(()) }
        let e = Entry { kind: kind.into(), mime: mime.into(), secret, size: content.len() as u64, at, sent, peer, pinned, preview: if kind == "image" { String::new() } else { preview(content) }, id };
        if !std::fs::metadata(self.file(&e)).is_ok_and(|m| m.len() == e.size) { self.make_folder()?; write_private(&self.file(&e), content)? }
        self.clips.retain(|o| o.id != e.id);
        let place = self.clips.iter().position(|o| o.at <= at).unwrap_or(self.clips.len());
        self.clips.insert(place, e);
        self.trim();
        self.save()
    }

    pub fn pin(&mut self, id: &str, on: bool) -> io::Result<()> {
        let Some(e) = self.clips.iter_mut().find(|e| e.id == id) else { return Ok(()) };
        e.pinned = on;
        // Unpinned past the limit, it's gone at once. That can be undone like any other removal.
        let gone = self.trim();
        self.offer(gone, None);
        self.save()
    }

    /// One after the other adds up: Undo brings back all of them.
    fn offer(&mut self, gone: Vec<Entry>, limit: Option<usize>) {
        if gone.is_empty() { return }
        let before = self.removed.take().filter(|r| r.at.elapsed() < UNDO);
        let limit = before.as_ref().and_then(|r| r.limit).or(limit);
        let mut clips = before.map_or(vec![], |r| r.clips);
        clips.retain(|c| gone.iter().all(|g| g.id != c.id));
        clips.extend(gone);
        self.removed = Some(Removed { clips, limit, at: Instant::now() });
    }

    /// Without ids: everything that isn't pinned.
    pub fn forget(&mut self, ids: &[String]) -> io::Result<()> {
        let (gone, stay): (Vec<_>, Vec<_>) = std::mem::take(&mut self.clips).into_iter().partition(|e| if ids.is_empty() { !e.pinned } else { ids.contains(&e.id) });
        self.clips = stay;
        self.offer(gone, None);
        self.save()
    }

    pub fn undo(&mut self) -> io::Result<()> {
        let Some(r) = self.removed.take().filter(|r| r.at.elapsed() < UNDO) else { return Ok(()) };
        if let Some(l) = r.limit { self.settings.limit = l }
        for e in r.clips {
            // The same may have been copied again since; it keeps the pin then.
            match self.clips.iter_mut().find(|o| o.id == e.id) { Some(o) => o.pinned |= e.pinned, None => self.clips.push(e) }
        }
        self.clips.sort_by_key(|e| std::cmp::Reverse(e.at));
        self.trim();
        self.save()
    }

    pub fn change(&mut self, limit: Option<usize>, hides: Option<bool>, shortcut: Option<String>) -> io::Result<()> {
        let before = self.settings.limit;
        if let Some(l) = limit { self.settings.limit = l.min(LIMITS[LIMITS.len() - 1]) }
        if let Some(h) = hides { self.settings.hides = h }
        if let Some(s) = shortcut { self.settings.shortcut = s }
        let gone = self.trim();
        self.offer(gone, Some(before));
        self.save()
    }

    /// Deletes for good what can't be brought back any more. True if there was something.
    pub fn expire(&mut self) -> bool {
        if self.removed.as_ref().is_none_or(|r| r.at.elapsed() < UNDO) { return false }
        self.removed = None;
        self.sweep();
        true
    }

    fn trim(&mut self) -> Vec<Entry> {
        let mut room = self.settings.limit;
        let (stay, gone) = std::mem::take(&mut self.clips).into_iter().partition(|e| e.pinned || { let fits = room > 0; room = room.saturating_sub(1); fits });
        self.clips = stay;
        gone
    }

    fn make_folder(&self) -> io::Result<()> {
        std::fs::create_dir_all(&self.folder)?;
        #[cfg(unix)]
        std::fs::set_permissions(&self.folder, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        Ok(())
    }

    fn save(&self) -> io::Result<()> {
        self.make_folder()?;
        write_private(&self.folder.join("index.json"), &serde_json::to_vec(&Saved { settings: self.settings.clone(), clips: self.clips.clone() })?)?;
        self.sweep();
        Ok(())
    }

    /// Removes contents that nothing refers to.
    fn sweep(&self) {
        let undo = self.removed.iter().flat_map(|r| &r.clips);
        let keep: std::collections::HashSet<&str> = self.clips.iter().chain(undo).map(|e| e.id.as_str()).chain(["index.json"]).collect();
        for f in std::fs::read_dir(&self.folder).into_iter().flatten().flatten() { if f.file_name().to_str().is_none_or(|n| !keep.contains(n)) { let _ = std::fs::remove_file(f.path()); } }
    }
}

/// The clips that have `words`, those that have them only further down with the words around. Never looks into hidden ones: finding one by its text would
/// give the text away. Reads whole files, so not on a thread that others wait for.
pub fn search(clips: Vec<(Entry, PathBuf)>, words: &str, hides: bool) -> Vec<(Entry, Option<String>)> {
    let needle = fold(&one_line(words, 1_000));
    if needle.is_empty() { return clips.into_iter().map(|(e, _)| (e, None)).collect() }
    clips.into_iter().filter(|(e, _)| !(hides && e.secret)).filter_map(|(e, file)| {
        if let Some(at) = fold(&e.preview).find(&needle) {
            // Too far to the right to be seen in a row of the list.
            let shown = if at > 60 { excerpt(&e.preview, &needle) } else { None };
            return Some((e, shown))
        }
        if e.peer.as_deref().is_some_and(|p| fold(p).contains(&needle)) { return Some((e, None)) }
        // Is there more than the preview has?
        if e.kind == "image" || e.size as usize <= PREVIEW && e.preview.chars().count() < PREVIEW { return None }
        let text = String::from_utf8(std::fs::read(file).ok()?).ok()?;
        excerpt(&one_line(&text, usize::MAX), &needle).map(|x| (e, Some(x)))
    }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Folder(PathBuf);
    impl Drop for Folder { fn drop(&mut self) { let _ = std::fs::remove_dir_all(&self.0); } }
    fn folder(name: &str) -> Folder { Folder(std::env::temp_dir().join(format!("syncliko-recent-{name}-{}", std::process::id()))) }
    fn text(r: &mut Recent, t: &str, at: i64) { r.add("text", "text/plain;charset=utf-8", false, t.as_bytes(), at, true, None).unwrap() }
    fn shown(r: &Recent) -> Vec<String> { r.list().into_iter().map(|e| e.preview).collect() }
    fn id(r: &Recent, t: &str) -> String { r.list().into_iter().find(|e| e.preview == t).unwrap().id }

    #[test]
    fn keeps_the_newest_and_the_pinned() {
        let f = folder("keeps");
        let mut r = Recent::open(&f.0);
        for i in 0..35 { text(&mut r, &format!("clip {i}"), i) }
        assert_eq!((r.list().len(), shown(&r)[0].as_str(), shown(&r)[29].as_str()), (30, "clip 34", "clip 5"));
        // The oldest one, pinned, outlives the others
        let oldest = id(&r, "clip 5");
        r.pin(&oldest, true).unwrap();
        text(&mut r, "clip 35", 35);
        assert_eq!((r.list().len(), shown(&r)[0].as_str(), shown(&r)[30].as_str()), (31, "clip 5", "clip 6"));
        // Copied again it moves up and stays pinned; an older copy of the same changes nothing
        r.add("text", "text/plain", false, b"clip 5", 40, false, Some("Pixel".into())).unwrap();
        text(&mut r, "clip 5", 3);
        let e = r.find(&oldest).unwrap();
        assert_eq!((e.at, e.pinned, e.sent, e.peer.as_deref()), (40, true, false, Some("Pixel")));
        // All of it is there after a restart, and nothing else in the folder
        std::fs::write(f.0.join("recent/stray"), "x").unwrap();
        let again = Recent::open(&f.0);
        assert_eq!(again.list(), r.list());
        assert_eq!(std::fs::read_dir(f.0.join("recent")).unwrap().count(), 32);
        assert_eq!(again.read(&oldest).unwrap().1, b"clip 5");
    }

    #[test]
    fn brings_back_what_was_removed() {
        let f = folder("undo");
        let mut r = Recent::open(&f.0);
        for (i, t) in ["a", "b", "c"].iter().enumerate() { text(&mut r, t, i as i64) }
        let b = id(&r, "b");
        r.forget(std::slice::from_ref(&b)).unwrap();
        assert_eq!((shown(&r), r.removed()), (vec!["c".into(), "a".into()], 1));
        r.undo().unwrap();
        assert_eq!((shown(&r), r.removed()), (vec!["c".into(), "b".into(), "a".into()], 0));
        assert!(r.read(&b).is_some());
        // One after the other they add up
        r.forget(std::slice::from_ref(&b)).unwrap();
        let a = id(&r, "a");
        r.forget(&[a]).unwrap();
        assert_eq!(r.removed(), 2);
        r.undo().unwrap();
        assert_eq!(shown(&r).len(), 3);
        r.pin(&b, true).unwrap();
        r.forget(&[]).unwrap();
        assert_eq!((shown(&r), r.removed()), (vec!["b".to_string()], 2));
        r.undo().unwrap();
        r.change(Some(0), None, None).unwrap();
        assert_eq!((shown(&r).len(), r.settings.limit), (1, 0));
        text(&mut r, "not kept", 9);
        assert_eq!(shown(&r).len(), 1);
        r.undo().unwrap();
        assert_eq!((shown(&r).len(), r.settings.limit), (3, 30));
        // Too late
        r.forget(&[]).unwrap();
        r.removed.as_mut().unwrap().at = Instant::now().checked_sub(UNDO).unwrap();
        assert!(r.expire() && !r.expire());
        r.undo().unwrap();
        assert_eq!(shown(&r).len(), 1);
        assert_eq!(std::fs::read_dir(f.0.join("recent")).unwrap().count(), 2);
    }

    #[test]
    fn finds_words_anywhere() {
        let f = folder("search");
        let mut r = Recent::open(&f.0);
        text(&mut r, "Ёлка и Café", 1);
        text(&mut r, &format!("{} начало\nконца ИГЛА\tв стоге {}", "сено ".repeat(5_000), "сено ".repeat(5_000)), 2);
        r.add("text", "text/plain", true, "игла секрет".as_bytes(), 3, false, Some("Pixel".into())).unwrap();
        r.add("image", "image/png", false, "игла".as_bytes(), 4, false, Some("Pixel".into())).unwrap();
        let find = |r: &Recent, w: &str, hides: bool| { search(r.list().into_iter().map(|e| { let f = r.file(&e); (e, f) }).collect(), w, hides) };
        assert_eq!(find(&r, "елка", true).len(), 1);
        assert_eq!(find(&r, " CAFE ", true).len(), 1);
        let deep = find(&r, "игла", true);
        assert_eq!(deep.len(), 1);
        assert!(deep[0].1.as_deref().unwrap().starts_with("…о сено начало конца ИГЛА в стоге сено"), "{:?}", deep[0].1);
        assert_eq!(find(&r, "игла", false).len(), 2);
        assert_eq!(find(&r, "pixel", true).len(), 1); // not the secret
        assert_eq!(find(&r, "нет такого", false).len(), 0);
        // Across the end of a line, and visible although it is at the end of the preview
        assert_eq!(find(&r, "начало  конца", true).len(), 1);
        text(&mut r, &format!("{} иголка", "a".repeat(100)), 5);
        assert!(find(&r, "иголка", true)[0].1.as_deref().unwrap().ends_with("a иголка"));
        assert_eq!(find(&r, "  ", true).len(), 5);
    }

    #[test]
    fn private_and_careful() {
        let f = folder("private");
        let mut r = Recent::open(&f.0);
        text(&mut r, "x\n\n  y\tz", 1);
        assert_eq!(shown(&r), ["x y z"]);
        #[cfg(unix)]
        for p in ["recent", "recent/index.json"] { use std::os::unix::fs::PermissionsExt; assert_eq!(std::fs::metadata(f.0.join(p)).unwrap().permissions().mode() & 0o077, 0, "{p}") }
        // A changed file isn't pasted, a name that isn't one of ours isn't opened
        let e = r.list().remove(0);
        std::fs::write(r.file(&e), "changed!").unwrap();
        assert!(r.read(&e.id).is_none());
        std::fs::write(f.0.join("recent/index.json"), r#"{"limit":30,"clips":[{"id":"../state.json","kind":"text","mime":"","secret":false,"size":1,"at":1,"sent":true}]}"#).unwrap();
        assert!(Recent::open(&f.0).list().is_empty());
        std::fs::write(f.0.join("recent/index.json"), "{").unwrap();
        assert_eq!(Recent::open(&f.0).settings, Settings::default());
    }
}
