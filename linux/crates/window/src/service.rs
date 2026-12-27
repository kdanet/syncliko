//! The connection to the service: JSON lines over its socket (crates/cli/src/api.rs).

use gtk::glib;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};

fn socket() -> PathBuf {
    let own = std::env::var_os("SYNCLIKO_HOME").map(PathBuf::from);
    let runtime = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).filter(|p| p.is_dir() && own.is_none());
    runtime.or(own).unwrap_or_else(|| glib::user_data_dir().join("syncliko")).join("syncliko.sock")
}

/// Whether we may still start it. Once: when it stops later, somebody wanted that.
static MAY_START: AtomicBool = AtomicBool::new(true);
pub fn try_again() { MAY_START.store(true, Ordering::Relaxed) }

/// The clipboard belongs to the agent, which comes with the session. Right after installing there is none yet.
pub fn start_agent() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| if let Ok(mut c) = std::process::Command::new("syncliko").arg("agent").stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).process_group(0).spawn() { std::thread::spawn(move || c.wait()); })
}

fn connect() -> Option<UnixStream> {
    UnixStream::connect(socket()).ok().or_else(|| {
        if !MAY_START.swap(false, Ordering::Relaxed) { return None }
        // Not running: ask systemd, else start it ourselves.
        let started = std::process::Command::new("systemctl").args(["--user", "start", "syncliko.service"]).status().is_ok_and(|s| s.success());
        if !started { let _ = std::process::Command::new("syncliko").arg("run").spawn(); }
        (0..30).find_map(|_| { std::thread::sleep(std::time::Duration::from_millis(200)); UnixStream::connect(socket()).ok() })
    })
}

/// A conversation: what's sent into the first channel goes to the service, its answers come out of the second. Ends with the first
/// one closed or the service gone.
pub fn talk(first: Value) -> (async_channel::Sender<Value>, async_channel::Receiver<Value>) {
    let (to, to_rx) = async_channel::unbounded::<Value>();
    let (from_tx, from) = async_channel::unbounded();
    std::thread::spawn(move || {
        let Some(mut s) = connect() else { let _ = from_tx.send_blocking(json!({"is": "error", "code": "noService", "message": "stopped"})); return };
        let Ok(read) = s.try_clone() else { return };
        std::thread::spawn(move || for l in BufReader::new(read).lines() { let Some(v) = l.ok().and_then(|l| serde_json::from_str(&l).ok()) else { return }; if from_tx.send_blocking(v).is_err() { return } });
        if writeln!(s, "{first}").is_err() { return }
        while let Ok(v) = to_rx.recv_blocking() { if writeln!(s, "{v}").is_err() { return } }
        let _ = s.shutdown(std::net::Shutdown::Both);
    });
    (to, from)
}

/// One question, one answer.
pub async fn ask(request: Value) -> Value {
    let (_open, answers) = talk(request);
    answers.recv().await.unwrap_or_else(|_| json!({"is": "error", "message": "the service stopped"}))
}
