//! Several devices on one machine, over real TCP and TLS.

use std::collections::BTreeSet;
use std::net::{IpAddr, Ipv4Addr};
use std::path::Path;
use std::time::Duration;
use syncliko_net::*;
use syncliko_protocol::clip::ClipHeader;
use syncliko_protocol::crypto::Key;
use tokio::sync::broadcast::Receiver;
use tokio::time::timeout;

struct Test { node: Node, events: Receiver<Event>, dir: tempfile::TempDir }

fn config(dir: &Path, name: &str, headless: bool) -> Config {
    Config { folder: dir.join("state"), name: Some(name.into()), os: "test".into(), version: "0".into(), headless, port: Some(0), bind: Some(IpAddr::V4(Ipv4Addr::LOCALHOST)), discover: false, received: dir.join("received") }
}

async fn device(name: &str) -> Test { start(name, false).await }
async fn start(name: &str, headless: bool) -> Test {
    let dir = tempfile::tempdir().unwrap();
    let node = Node::start(config(dir.path(), name, headless)).await.unwrap();
    Test { events: node.events(), node, dir }
}

impl Test {
    async fn wait<T>(&mut self, what: &str, mut f: impl FnMut(&Event) -> Option<T>) -> T {
        timeout(Duration::from_secs(20), async { loop { let e = self.events.recv().await.expect("events"); if let Some(t) = f(&e) { return t } } }).await.unwrap_or_else(|_| panic!("no {what}"))
    }
    async fn until(&self, what: &str, f: impl Fn(&Status) -> bool) -> Status {
        let r = timeout(Duration::from_secs(20), async { loop { let s = self.node.status().await; if f(&s) { return s } tokio::time::sleep(Duration::from_millis(30)).await } }).await;
        match r { Ok(s) => s, Err(_) => panic!("not {what}: {:#?}", self.node.status().await) }
    }
    async fn sees(&self, n: usize) { self.until(&format!("connected to {n}"), |s| s.devices.iter().filter(|d| matches!(d.link, Link::Connected { .. })).count() == n).await; }
    async fn copy(&self, text: &str) -> usize { let (h, c) = ClipHeader::text(text, self.node.key, false, 0); self.node.copy(h, c, vec![]).await }
    async fn gets(&mut self, text: &str) { self.wait(&format!("clip {text}"), |e| match e { Event::Clip { clip, apply: true, .. } if clip.text() == Some(text) => Some(()), _ => None }).await }
}

/// The addresses in an invite are those of the network; tests stay on localhost.
async fn local_invite(t: &Test, compare: bool) -> String { let mut i = t.node.open_pairing(compare).await.unwrap(); i.hosts = vec!["127.0.0.1".into()]; i.url() }

async fn pair(inviter: &mut Test, joiner: &mut Test) {
    let url = local_invite(inviter, false).await;
    joiner.node.join(Joining::Invite(url));
    let compare = |e: &Event| match e { Event::Compare { digits, .. } => Some(digits.clone()), Event::PairingFailed(e) => panic!("{e}"), _ => None };
    let a = inviter.wait("digits", compare).await;
    let b = joiner.wait("digits", compare).await;
    assert_eq!(a, b);
    inviter.node.answer(true, None);
    joiner.node.answer(true, None);
    inviter.wait("pairing", |e| matches!(e, Event::Paired { .. }).then_some(())).await;
    joiner.wait("pairing", |e| matches!(e, Event::Paired { .. }).then_some(())).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn paired_once_known_to_all() {
    let (mut mac, mut phone, mut pc) = (device("Mac").await, device("Pixel").await, device("PC").await);
    pair(&mut mac, &mut phone).await;
    mac.sees(1).await; phone.sees(1).await;
    pair(&mut pc, &mut phone).await; // the PC shows the code, the phone brings it into its network
    for t in [&mac, &phone, &pc] { t.sees(2).await }
    let s = mac.node.status().await;
    assert_eq!(s.devices.iter().find(|d| d.name == "PC").unwrap().added_by.as_deref(), Some("Pixel"));

    assert_eq!(pc.copy("от ПК всем").await, 2);
    mac.gets("от ПК всем").await; phone.gets("от ПК всем").await;
    phone.copy("https://a.example").await;
    mac.gets("https://a.example").await; pc.gets("https://a.example").await;

    // A big one: announced, and fetched once by each.
    let image: Vec<u8> = (0..5_000_000u32).map(|i| (i * 7 >> 3) as u8).collect();
    mac.node.copy(ClipHeader::new("image", "image/png", &image, mac.node.key, true, 0), image.clone(), vec![]).await;
    for t in [&mut phone, &mut pc] {
        let c = t.wait("image", |e| match e { Event::Clip { clip, apply: true, .. } if clip.header.kind == "image" => Some(clip.clone()), _ => None }).await;
        assert!(*c.content == image && c.header.sensitive);
    }

    // The phone is lost and removed on the PC. The Mac hears of it and stays.
    pc.node.remove(BTreeSet::from([phone.node.key])).await.unwrap();
    phone.wait("the news", |e| matches!(e, Event::Removed { by } if by == "PC").then_some(())).await;
    mac.sees(1).await; pc.sees(1).await;
    mac.copy("после удаления").await;
    pc.gets("после удаления").await;
    assert!(phone.node.current().await.unwrap().text().is_none(), "the phone still has the image and nothing newer");
    assert_eq!(phone.copy("я ещё тут").await, 0);
}

#[tokio::test(flavor = "multi_thread")]
async fn survives_a_restart_and_brings_what_was_missed() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    let (key, port) = (b.node.key, b.node.port);
    b.node.quit().await;
    let Test { node, events, dir } = b;
    drop((node, events));
    a.sees(0).await;
    a.copy("пока тебя не было").await;
    let node = Node::start(Config { port: None, ..config(dir.path(), "B", false) }).await.unwrap();
    assert_eq!((node.key, node.port), (key, port), "the same key and port");
    let mut b = Test { events: node.events(), node, dir };
    b.gets("пока тебя не было").await;
    b.copy("и обратно").await;
    a.gets("и обратно").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_gets_nothing_by_itself() {
    let (mut mac, mut vps) = (device("Mac").await, start("vps-1", true).await);
    pair(&mut mac, &mut vps).await;
    mac.sees(1).await; vps.sees(1).await;
    assert!(vps.node.status().await.limited);
    assert_eq!(mac.copy("секрет").await, 0);
    assert_eq!(vps.node.ask().await, 1);
    let key = mac.wait("the question", |e| match e { Event::Asked { key, name } if name == "vps-1" => Some(*key), _ => None }).await;
    assert!(vps.node.current().await.is_none());
    mac.node.give(key, true, 0);
    vps.gets("секрет").await;
    vps.copy("вывод команды").await;
    mac.wait("an offer", |e| match e { Event::Offered { clip, from } if clip.text() == Some("вывод команды") && from == "vps-1" => Some(()), _ => None }).await;
    assert_eq!(mac.node.current().await.unwrap().text(), Some("секрет"));
    assert!(vps.node.remove(BTreeSet::from([mac.node.key])).await.is_err());
}

#[tokio::test(flavor = "multi_thread")]
async fn files_arrive_whole_and_go_on_after_a_break() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    let path = a.dir.path().join("отчёт.bin");
    let content: Vec<u8> = (0..30_000_000u32).map(|i| (i ^ i >> 9) as u8).collect();
    std::fs::write(&path, &content).unwrap();
    a.node.send_file(b.node.key, path.clone()).await;
    b.wait("a part", |e| matches!(e, Event::File(t) if t.bytes > 3_000_000).then_some(())).await;
    a.node.switch(b.node.key, false); // hangs up in the middle
    a.sees(0).await;
    a.node.switch(b.node.key, true);
    let done = |e: &Event| match e { Event::File(Transfer { state: FileState::Done(p), .. }) => Some(p.clone()), Event::File(Transfer { state: FileState::Failed(e), .. }) => panic!("{e}"), _ => None };
    let place = b.wait("the file", done).await.unwrap();
    assert_eq!(place.file_name().unwrap(), "отчёт.bin");
    assert!(std::fs::read(&place).unwrap() == content);
    a.wait("the confirmation", done).await;
    a.node.send_file(b.node.key, path).await;
    assert_eq!(b.wait("a second one", done).await.unwrap().file_name().unwrap(), "отчёт 2.bin");
}

#[tokio::test(flavor = "multi_thread")]
async fn refuses_strangers_and_used_codes() {
    let (mut a, mut b, mut c) = (device("A").await, device("B").await, device("C").await);
    let url = local_invite(&a, false).await;
    b.node.join(Joining::Invite(url.clone()));
    a.wait("digits", |e| matches!(e, Event::Compare { .. }).then_some(())).await;
    a.node.answer(false, None);
    assert_eq!(b.wait("a refusal", |e| match e { Event::PairingFailed(e) => Some(*e), _ => None }).await, PairError::Declined);
    c.node.join(Joining::Invite(url));
    assert_eq!(c.wait("a refusal", |e| match e { Event::PairingFailed(e) => Some(*e), _ => None }).await, PairError::Expired);
    c.node.join(Joining::Invite("syncliko://pair/AAAA".into()));
    assert_eq!(c.wait("a refusal", |e| match e { Event::PairingFailed(e) => Some(*e), _ => None }).await, PairError::BadInvite);
    assert!(a.node.status().await.devices.is_empty());
    let _: Key = a.node.key;
}

#[tokio::test(flavor = "multi_thread")]
async fn whoever_leaves_tells_the_others_later() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    b.node.leave().await.unwrap();
    a.until("alone", |s| s.devices.is_empty()).await;
    assert!(b.node.status().await.nets.is_empty());
    // And can come back.
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn two_that_call_each_other_end_up_with_one_connection() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    for _ in 0..5 {
        a.node.switch(b.node.key, false); a.sees(0).await;
        a.node.switch(b.node.key, true);
        a.node.wake(); b.node.wake();
        a.sees(1).await; b.sees(1).await;
        tokio::time::sleep(Duration::from_millis(400)).await;
        a.copy("раз").await;
        b.gets("раз").await;
    }
}

#[tokio::test(flavor = "multi_thread")]
async fn two_that_slept_find_each_other() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    // Both said goodbye, so by the rule neither may call the other.
    tokio::join!(a.node.sleep(), b.node.sleep());
    a.sees(0).await; b.sees(0).await;
    tokio::time::sleep(Duration::from_secs(3)).await;
    a.sees(0).await;
    a.node.wake(); b.node.wake();
    a.sees(1).await; b.sees(1).await;
    // Waking up with a live connection keeps it.
    a.node.wake();
    tokio::time::sleep(Duration::from_secs(4)).await;
    a.sees(1).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_declined_pairing_leaves_nothing_behind() {
    let (mut a, mut b, mut c) = (device("A").await, device("B").await, device("C").await);
    let url = local_invite(&a, false).await;
    b.node.join(Joining::Invite(url));
    let compare = |e: &Event| matches!(e, Event::Compare { .. }).then_some(());
    a.wait("digits", compare).await; b.wait("digits", compare).await;
    a.node.answer(true, None); // starts a network for this
    tokio::time::sleep(Duration::from_millis(200)).await;
    b.node.answer(false, None);
    for t in [&mut a, &mut b] { t.wait("a refusal", |e| matches!(e, Event::PairingFailed(PairError::Declined)).then_some(())).await }
    assert!(a.node.status().await.nets.is_empty() && b.node.status().await.nets.is_empty());
    // Two devices in different networks can't pair, so this fails if A kept one.
    pair(&mut c, &mut b).await;
    b.sees(1).await; // has C's network by now, so it can add A to it
    pair(&mut b, &mut a).await;
    for t in [&a, &b, &c] { t.sees(2).await }
}

#[tokio::test(flavor = "multi_thread")]
async fn a_paused_device_does_not_answer_and_a_refused_file_stays_away() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    a.copy("раз").await; b.gets("раз").await;
    a.node.set_mode(Mode::Paused);
    b.until("paused", |s| s.devices.iter().any(|d| d.link == Link::Paused)).await;
    assert_eq!(b.node.ask().await, 1);
    b.wait("a refusal", |e| matches!(e, Event::Refused(m) if m == "paused").then_some(())).await;
    a.node.set_mode(Mode::Auto);

    let path = a.dir.path().join("big.bin");
    std::fs::write(&path, vec![7u8; 60_000_000]).unwrap();
    a.node.send_file(b.node.key, path).await;
    let id = b.wait("a part", |e| match e { Event::File(t) if t.bytes > 1_000_000 => Some(t.id.clone()), _ => None }).await;
    a.node.switch(b.node.key, false);
    b.sees(0).await;
    b.node.cancel_file(id);
    a.node.switch(b.node.key, true);
    a.wait("the refusal", |e| match e { Event::File(Transfer { state: FileState::Failed(_), .. }) => Some(()), Event::File(Transfer { state: FileState::Done(_), .. }) => panic!("it came all the same"), _ => None }).await;
    assert!(std::fs::read_dir(b.dir.path().join("received")).unwrap().next().is_none());
}

#[tokio::test(flavor = "multi_thread")]
async fn what_was_copied_during_a_pause_stays_here() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    a.copy("раз").await; b.gets("раз").await;
    a.node.set_mode(Mode::Paused);
    assert_eq!(a.copy("пароль").await, 0);
    a.node.set_mode(Mode::Auto);
    // Neither to somebody who comes back nor to somebody who asks
    b.node.switch(a.node.key, false); b.sees(0).await;
    b.node.switch(a.node.key, true); b.sees(1).await;
    b.until("in sync", |s| s.devices.iter().any(|d| matches!(d.link, Link::Connected { .. }))).await;
    assert_eq!(b.node.ask().await, 1);
    b.wait("a refusal", |e| match e { Event::Refused(_) => Some(()), Event::Clip { clip, .. } => panic!("got {:?}", clip.text()), _ => None }).await;
    a.copy("два").await; b.gets("два").await;
}

#[tokio::test(flavor = "multi_thread")]
async fn a_server_that_may_ask_for_a_while() {
    let (mut mac, mut vps) = (device("Mac").await, start("vps-1", true).await);
    pair(&mut mac, &mut vps).await;
    mac.sees(1).await; vps.sees(1).await;
    mac.copy("раз").await;
    vps.node.ask().await;
    let key = mac.wait("the question", |e| match e { Event::Asked { key, .. } => Some(*key), _ => None }).await;
    mac.node.give(key, true, 10);
    vps.gets("раз").await;
    mac.copy("два").await;
    vps.node.ask().await;
    vps.gets("два").await;
    // Saying no ends it
    mac.node.give(key, false, 0);
    vps.wait("a refusal", |e| matches!(e, Event::Refused(_)).then_some(())).await;
    vps.node.ask().await;
    mac.wait("a question", |e| matches!(e, Event::Asked { .. }).then_some(())).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn whoever_was_put_out_can_put_out_the_thief() {
    let (mut a, mut b, mut thief) = (device("A").await, device("B").await, device("Thief").await);
    pair(&mut b, &mut a).await;
    a.sees(1).await; b.sees(1).await;
    pair(&mut thief, &mut a).await; // A calls both, so it can tell them where the other is
    for t in [&a, &b, &thief] { t.sees(2).await }
    thief.node.remove(BTreeSet::from([b.node.key])).await.unwrap();
    b.wait("the news", |e| matches!(e, Event::Removed { .. }).then_some(())).await;
    b.node.remove(BTreeSet::from([thief.node.key])).await.unwrap();
    // But not from a network it left by itself
    a.sees(1).await;
    a.node.leave().await.unwrap();
    assert!(a.node.remove(BTreeSet::from([thief.node.key])).await.is_err());
}

#[tokio::test(flavor = "multi_thread")]
async fn a_file_for_a_removed_device_ends() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    pair(&mut a, &mut b).await;
    a.sees(1).await; b.sees(1).await;
    a.node.switch(b.node.key, false); a.sees(0).await;
    let path = a.dir.path().join("x.bin");
    std::fs::write(&path, b"x").unwrap();
    let id = a.node.send_file(b.node.key, path.clone()).await;
    a.node.remove(BTreeSet::from([b.node.key])).await.unwrap();
    let t = a.wait("the end", |e| match e { Event::File(t) if matches!(t.state, FileState::Failed(_)) => Some(t.clone()), _ => None }).await;
    assert_eq!((t.id, t.source), (id, Some(path)));
}

/// Anybody can open connections and say nothing.
#[tokio::test(flavor = "multi_thread")]
async fn silent_callers_do_not_keep_others_out() {
    let (mut a, mut b) = (device("A").await, device("B").await);
    let mut silent = vec![];
    for _ in 0..100 { silent.push(tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, a.node.port)).await.unwrap()) }
    pair(&mut a, &mut b).await;
    a.sees(1).await;
    drop(silent);
}
