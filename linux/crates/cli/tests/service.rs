//! Two services of the real program on one machine, asked over their sockets as the window and the agent do it.
#![cfg(target_os = "linux")]

use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

struct Service { child: Child, home: PathBuf }
impl Drop for Service { fn drop(&mut self) { let _ = self.child.kill(); let _ = self.child.wait(); let _ = std::fs::remove_dir_all(&self.home); } }

struct Talk(BufReader<UnixStream>);
impl Talk {
    fn say(&mut self, v: Value) { writeln!(self.0.get_mut(), "{v}").unwrap() }
    fn next(&mut self) -> Value { let mut l = String::new(); self.0.read_line(&mut l).unwrap(); serde_json::from_str(&l).unwrap_or(Value::Null) }
    fn ask(&mut self, v: Value) -> Value { self.say(v); self.next() }
    fn until(&mut self, what: &str) -> Value { loop { let v = self.next(); assert!(!v.is_null(), "no {what}"); if v["is"] == what { return v } } }
}

fn command(home: &PathBuf) -> Command { let mut c = Command::new(env!("CARGO_BIN_EXE_syncliko")); c.env("SYNCLIKO_HOME", home).env("SYNCLIKO_RECEIVED", home.join("received")).env_remove("DISPLAY").env_remove("WAYLAND_DISPLAY"); c }

fn start(name: &str) -> Service {
    let home = std::env::temp_dir().join(format!("sk-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    let child = command(&home).args(["run", "--name", name, "--port", "0", "--no-discovery"]).stderr(Stdio::null()).spawn().unwrap();
    let s = Service { child, home };
    let end = Instant::now() + Duration::from_secs(10);
    while UnixStream::connect(s.home.join("syncliko.sock")).is_err() { assert!(Instant::now() < end); std::thread::sleep(Duration::from_millis(50)) }
    s
}

impl Service {
    fn talk(&self) -> Talk { let s = UnixStream::connect(self.home.join("syncliko.sock")).unwrap(); s.set_read_timeout(Some(Duration::from_secs(20))).unwrap(); Talk(BufReader::new(s)) }
    fn ask(&self, v: Value) -> Value { self.talk().ask(v) }
    /// What the agent of a desktop does first.
    fn desktop(&self) -> Talk { let mut t = self.talk(); assert_eq!(t.ask(json!({"do": "watch", "desktop": true}))["is"], "ok"); t }
    fn recent(&self, search: &str) -> Vec<Value> { self.ask(json!({"do": "recent", "search": search}))["clips"].as_array().unwrap().clone() }
    fn run(&self, args: &[&str], input: &str) -> std::process::Output {
        let mut c = command(&self.home).args(args).stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
        c.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        c.wait_with_output().unwrap()
    }
}

fn pair(a: &Service, b: &Service) {
    let (mut one, mut other) = (a.talk(), b.talk());
    let url = one.ask(json!({"do": "pair"}))["url"].as_str().unwrap().to_owned();
    other.say(json!({"do": "join", "invite": url}));
    for t in [&mut one, &mut other] { t.until("compare"); }
    for t in [&mut one, &mut other] { t.say(json!({"do": "answer", "yes": true})) }
    for t in [&mut one, &mut other] { t.until("done"); }
    let end = Instant::now() + Duration::from_secs(10);
    while a.ask(json!({"do": "status"}))["devices"][0]["state"] != "connected" { assert!(Instant::now() < end); std::thread::sleep(Duration::from_millis(50)) }
}

/// A service starts before the desktop does. Once the agent is there it isn't taken for a server any more.
#[test]
fn recent_files_and_the_agent() {
    let (a, b) = (start("PC"), start("Laptop"));
    let mut agent = a.desktop();
    let mut others = b.desktop();
    assert_eq!(a.talk().ask(json!({"do": "watch", "desktop": true}))["code"], "agent");
    pair(&a, &b);
    let s = a.ask(json!({"do": "status"}));
    assert_eq!((&s["limited"], &s["desktop"], &s["devices"][0]["limited"]), (&json!(false), &json!(true), &json!(false)));

    // From the clipboard: it goes to the other one and into both lists, but not back on this clipboard
    let copy = |text: &str, secret: bool| a.ask(json!({"do": "copy", "data": base64(text), "secret": secret, "here": true}));
    assert_eq!(copy("первая", false)["devices"], 1);
    let c = others.until("clip");
    assert_eq!((&c["apply"], &c["from"]), (&json!(true), &json!("PC")));
    copy("пароль", true);
    others.until("clip"); // by then it is kept
    let (mine, theirs) = (a.recent(""), b.recent(""));
    assert_eq!((&mine[0]["preview"], &mine[0]["secret"], &mine[0]["sent"], &mine[0]["peer"]), (&json!(""), &json!(true), &json!(true), &json!("Laptop")));
    assert_eq!((&theirs[1]["preview"], &theirs[1]["sent"], &theirs[1]["peer"]), (&json!("первая"), &json!(false), &json!("PC")));
    assert_eq!(std::fs::read_to_string(theirs[1]["file"].as_str().unwrap()).unwrap(), "первая");
    assert_eq!((a.recent("ПЕРВ").len(), a.recent("пароль").len()), (1, 0));

    // Picked: the agent puts it on the clipboard and pastes, the other one gets it like a new copy, and it moves up
    let first = mine[1]["id"].clone();
    assert_eq!(a.ask(json!({"do": "pick", "id": first, "paste": true}))["is"], "ok");
    let p = agent.until("put");
    assert_eq!((&p["data"], &p["paste"]), (&json!(base64("первая")), &json!(true)));
    assert_eq!(others.until("clip")["data"], base64("первая"));
    assert_eq!(a.recent("")[0]["id"], first);
    assert_eq!(a.ask(json!({"do": "pick", "id": "nothing"}))["code"], "gone");

    // Pin, clear, undo
    a.ask(json!({"do": "pin", "id": first, "on": true}));
    a.ask(json!({"do": "forget"}));
    assert_eq!((a.recent("").len(), &a.ask(json!({"do": "recent"}))["removed"]), (1, &json!(1)));
    a.ask(json!({"do": "undo"}));
    assert_eq!(a.recent("").len(), 2);
    a.ask(json!({"do": "keep", "hides": false, "shortcut": "Ctrl+Alt+V"}));
    let r = a.ask(json!({"do": "recent"}));
    assert_eq!((&r["clips"][1]["preview"], &r["shortcut"], &r["limit"]), (&json!("пароль"), &json!("Ctrl+Alt+V"), &json!(30)));

    // The command line puts a copy here, too
    let o = a.run(&["copy"], "из терминала");
    assert!(o.status.success(), "{o:?}");
    assert_eq!(agent.until("put")["paste"], false);
    assert_eq!(String::from_utf8(b.run(&["paste"], "").stdout).unwrap(), "из терминала");
    let o = b.run(&["copy", "--to", "PC"], "только ему");
    assert!(o.status.success(), "{o:?}");
    assert_eq!(String::from_utf8(b.run(&["paste"], "").stdout).unwrap(), "из терминала", "that is still what was copied last");

    // During a pause nothing goes anywhere, and nothing is kept
    a.ask(json!({"do": "pause", "on": true}));
    let before = a.recent("").len();
    copy("в паузе", false);
    let (all, one) = (a.run(&["copy"], "тоже в паузе"), a.run(&["copy", "--to", "Laptop"], "и это"));
    assert_eq!((all.status.code(), one.status.code(), a.recent("").len()), (Some(0), Some(5), before));
    a.ask(json!({"do": "pause", "on": false}));

    // A folder arrives as a zip, and both lists remember
    let folder = a.home.join("Отчёт");
    std::fs::create_dir_all(folder.join("внутри")).unwrap();
    std::fs::write(folder.join("внутри/a.txt"), "x".repeat(100_000)).unwrap();
    let o = a.run(&["send", folder.to_str().unwrap(), "--to", "Laptop"], "");
    assert!(o.status.success(), "{o:?}");
    let (sent, got) = (a.ask(json!({"do": "files"}))["files"][0].clone(), b.ask(json!({"do": "files"}))["files"][0].clone());
    assert_eq!((&sent["name"], &sent["state"], &sent["path"], &sent["peerName"]), (&json!("Отчёт.zip"), &json!("done"), &json!(folder), &json!("Laptop")));
    assert_eq!((&got["name"], &got["state"], &got["sending"]), (&json!("Отчёт.zip"), &json!("done"), &json!(false)));
    assert!(std::path::Path::new(got["path"].as_str().unwrap()).is_file());
    assert!(std::fs::read_dir(a.home.join("sending")).unwrap().next().is_none(), "the zip is gone");
    b.ask(json!({"do": "forgetFiles"}));
    assert_eq!(b.ask(json!({"do": "files"}))["files"], json!([]));

    // Two at once with one key would throw each other out
    let o = command(&a.home).args(["run"]).output().unwrap();
    assert!(!o.status.success() && String::from_utf8_lossy(&o.stderr).contains("running already"));
}

#[test]
fn a_server_keeps_nothing_and_commands_work_without_a_service() {
    let (a, mut b) = (start("Desk"), start("vps"));
    let mut agent = a.desktop();
    pair(&a, &b);
    assert_eq!(a.ask(json!({"do": "status"}))["devices"][0]["limited"], true);
    b.run(&["copy"], "лог");
    assert_eq!(agent.until("offered")["from"], "vps");
    assert_eq!((a.recent("").len(), b.recent("").len()), (0, 0));

    // Each command starts a service of its own and says goodbye only when a big copy has arrived
    b.child.kill().unwrap();
    b.child.wait().unwrap();
    let big = "0123456789".repeat(300_000);
    let o = b.run(&["copy"], &big);
    assert!(o.status.success(), "{o:?}");
    assert_eq!(agent.until("offered")["data"].as_str().unwrap().len(), big.len().div_ceil(3) * 4);
    let o = b.run(&["leave", "-y"], "");
    assert!(o.status.success(), "{o:?}");
    let end = Instant::now() + Duration::from_secs(5);
    while a.ask(json!({"do": "status"}))["devices"] != json!([]) { assert!(Instant::now() < end); std::thread::sleep(Duration::from_millis(50)) }
}

fn base64(text: &str) -> String { use base64::Engine; base64::engine::general_purpose::STANDARD.encode(text) }
