//! `syncliko`: the service and the command line. A command talks to the running service, or starts one for as long as it takes.

#[cfg(target_os = "linux")]
mod agent;
mod api;
mod daemon;
mod recent;
mod transfers;
mod updates;

use api::{Answer, DeviceInfo, Request, decode, encode};
use clap::{Parser, Subcommand};
use daemon::{Options, Paths};
use std::io::{self, IsTerminal, Read, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;

#[derive(Parser)]
#[command(name = "syncliko", version, about = "One clipboard for all your devices, without an account")]
struct Cli {
    /// Machine-readable output
    #[arg(long, global = true)] json: bool,
    #[command(subcommand)] command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Show a code that another device scans or pastes
    Pair {
        /// Let devices on the local network find this one instead, and compare digits
        #[arg(long)] nearby: bool,
        /// The new device is a full one, even if it's a server
        #[arg(long, conflicts_with = "limited")] full: bool,
        /// The new device gets nothing by itself and can't add others
        #[arg(long)] limited: bool,
    },
    /// Join the network of a device that shows a code. The invite is read from standard input
    Join {
        /// Pick a device on the local network instead
        #[arg(long)] nearby: bool,
    },
    /// List your devices
    Devices,
    /// Remove a device. What it had added is listed first
    Remove { device: Vec<String>, #[arg(short, long)] yes: bool },
    /// Take back devices that dropped out together with the one that had added them
    Adopt { device: Vec<String> },
    /// Leave the network
    Leave { #[arg(short, long)] yes: bool },
    /// Forget the network and begin a new one. The other devices have to be paired again
    StartOver { #[arg(short, long)] yes: bool },
    /// Copy standard input to your devices
    Copy {
        /// It's a password or the like: hide it in lists
        #[arg(long)] secret: bool,
        /// Only to this device
        #[arg(long)] to: Vec<String>,
        /// The type of an image, if it isn't recognised
        #[arg(long)] r#type: Option<String>,
    },
    /// Print what was copied last
    Paste {
        /// Show a secret on the screen
        #[arg(long)] reveal: bool,
        /// Don't end with a line break on a terminal
        #[arg(short, long)] no_newline: bool,
    },
    /// Give the clipboard to a server that asks for it
    Allow { device: String, /** Say no */ #[arg(long)] no: bool },
    /// Send files or folders to a device
    Send { #[arg(required = true)] file: Vec<PathBuf>, #[arg(long)] to: String },
    /// Print everything that happens
    Watch,
    /// Whether the service runs and who is connected
    Status,
    Pause,
    Resume,
    /// Run the service in the foreground
    Run {
        /// Join as a limited device. The default without a display
        #[arg(long)] headless: bool,
        #[arg(long)] port: Option<u16>,
        #[arg(long)] name: Option<String>,
        /// Neither announce this device on the local network nor look for others
        #[arg(long)] no_discovery: bool,
    },
    /// Look for a newer Syncliko on GitHub
    Updates {
        /// Whether to look once a day
        #[arg(long, value_name = "on|off", value_parser = clap::builder::PossibleValuesParser::new(["on", "off"]))] automatic: Option<String>,
    },
    /// Connect the clipboard of this desktop session with the service
    #[cfg(target_os = "linux")]
    Agent,
    /// Start the service with the system (systemd)
    Service { #[command(subcommand)] action: Service },
}

#[derive(Subcommand)]
enum Service { Install, Remove }

type Result<T> = std::result::Result<T, Failure>;
struct Failure(u8, String);
impl From<io::Error> for Failure { fn from(e: io::Error) -> Failure { Failure(1, e.to_string()) } }
fn fail<T>(code: u8, m: impl Into<String>) -> Result<T> { Err(Failure(code, m.into())) }

fn is_headless() -> bool { cfg!(target_os = "linux") && std::env::var_os("WAYLAND_DISPLAY").is_none() && std::env::var_os("DISPLAY").is_none() }

#[tokio::main]
async fn main() -> ExitCode {
    let cli = Cli::parse();
    match run(cli).await { Ok(()) => ExitCode::SUCCESS, Err(Failure(code, m)) => { if !m.is_empty() { eprintln!("syncliko: {}", harmless(&m)) } ExitCode::from(code) } }
}

/// Names and reasons come from other devices, and must not control the terminal.
fn harmless(text: &str) -> String { text.chars().map(|c| if c.is_control() && !matches!(c, '\n' | '\t') { '\u{fffd}' } else { c }).collect() }

struct Client { read: tokio::io::Lines<BufReader<tokio::net::unix::OwnedReadHalf>>, write: tokio::net::unix::OwnedWriteHalf, /** Runs only for this command. */ own: Option<(syncliko_net::Node, PathBuf)> }

impl Client {
    async fn open(paths: &Paths, start: bool) -> Result<Client> {
        let (stream, own) = match UnixStream::connect(&paths.socket).await {
            Ok(s) => (s, None),
            Err(_) if start => {
                match daemon::start(paths, Options { headless: is_headless(), port: None, name: None, discover: true }).await {
                    Ok((node, listener)) => {
                        tokio::spawn({ let (node, state) = (node.clone(), paths.state.clone()); async move { daemon::serve(node, listener, &state, false).await } });
                        (UnixStream::connect(&paths.socket).await?, Some((node, paths.socket.clone())))
                    }
                    // It starts this very moment, or another command runs one for itself.
                    Err(e) if e.kind() == io::ErrorKind::AddrInUse => {
                        let mut found = None;
                        for _ in 0..30 { tokio::time::sleep(Duration::from_millis(100)).await; if let Ok(s) = UnixStream::connect(&paths.socket).await { found = Some(s); break } }
                        (found.ok_or(e)?, None)
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            Err(_) => return fail(4, "the service isn't running; start it with `syncliko run` or `syncliko service install`"),
        };
        let (read, write) = stream.into_split();
        Ok(Client { read: BufReader::new(read).lines(), write, own })
    }

    async fn say(&mut self, r: &Request) -> Result<()> { let mut l = serde_json::to_vec(r).map_err(io::Error::from)?; l.push(b'\n'); Ok(self.write.write_all(&l).await?) }
    async fn next(&mut self) -> Result<Answer> { match self.read.next_line().await? { Some(l) => Ok(serde_json::from_str(&l).map_err(io::Error::from)?), None => fail(1, "the service stopped") } }

    async fn ask(&mut self, r: Request) -> Result<Answer> {
        self.say(&r).await?;
        match self.next().await? { Answer::Error { message, code } => fail(match code.as_str() { "nobody" | "noAnswer" => 5, "declined" => 6, "noDevice" => 3, "agent" => 8, _ => 1 }, message), a => Ok(a) }
    }

    async fn devices(&mut self) -> Result<(Vec<DeviceInfo>, Vec<DeviceInfo>)> { match self.ask(Request::Status).await? { Answer::Status { devices, orphans, .. } => Ok((devices, orphans)), _ => fail(1, "unexpected answer") } }

    /// With a service started just now, gives the devices a moment to connect.
    async fn connected(&mut self) -> Result<()> {
        if self.own.is_none() { return Ok(()) }
        for i in 0..50 {
            let (d, _) = self.devices().await?;
            if d.is_empty() { return fail(3, "no devices yet; pair one with `syncliko pair` or `syncliko join`") }
            if d.iter().any(|d| matches!(d.state.as_str(), "connected" | "overlay")) { if i > 0 { tokio::time::sleep(Duration::from_millis(300)).await } return Ok(()) }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        Ok(())
    }

    async fn close(self) { if let Some((node, socket)) = self.own { node.quit().await; daemon::remove_socket(&socket) } }
}

async fn line(prompt: &str) -> String {
    eprint!("{prompt}");
    let _ = io::stderr().flush();
    read_answer().await
}
/// One reader for all questions: it may have read ahead when the answers come from a script.
async fn read_answer() -> String {
    static INPUT: std::sync::OnceLock<tokio::sync::Mutex<BufReader<tokio::io::Stdin>>> = std::sync::OnceLock::new();
    let mut s = String::new();
    let _ = INPUT.get_or_init(|| tokio::sync::Mutex::new(BufReader::new(tokio::io::stdin()))).lock().await.read_line(&mut s).await;
    s.trim().to_owned()
}
async fn yes(prompt: &str) -> bool { matches!(line(&format!("{prompt} [y/N] ")).await.to_lowercase().as_str(), "y" | "yes" | "д" | "да") }

/// Both colours are set, or the code couldn't be scanned on a light or a dark theme.
fn qr(url: &str) -> String {
    // The scheme has to stay lowercase, or a phone's camera wouldn't open the app.
    let Ok(code) = qrcode::QrCode::with_error_correction_level(url, qrcode::EcLevel::L) else { return String::new() };
    let (w, cells) = (code.width() as i32, code.to_colors());
    let dark = |x: i32, y: i32| x >= 0 && y >= 0 && x < w && y < w && cells[(y * w + x) as usize] == qrcode::Color::Dark;
    let mut out = String::new();
    for y in (-3..w + 3).step_by(2) {
        out.push_str("\x1b[38;2;0;0;0;48;2;255;255;255m");
        for x in -3..w + 3 { out.push(match (dark(x, y), dark(x, y + 1)) { (true, true) => '█', (true, false) => '▀', (false, true) => '▄', _ => ' ' }) }
        out.push_str("\x1b[0m\n");
    }
    out
}

async fn pairing(c: &mut Client, first: Request) -> Result<()> {
    if !is_headless() { c.ask(Request::HasDesktop).await?; }
    c.say(&first).await?;
    loop {
        match c.next().await? {
            Answer::Invite { url } if url.is_empty() => eprintln!("On the other device choose “Add a device” and pick this one. Waiting for 2 minutes…"),
            Answer::Invite { url } => {
                if io::stderr().is_terminal() { eprint!("{}", qr(&url)) }
                eprintln!("Scan the code with Syncliko on your phone, or paste this into `syncliko join` or the app on another computer:\n");
                println!("{url}");
                eprintln!("\nIt works once, for 5 minutes. Don't show it to others.");
            }
            Answer::Compare { digits, name, os, devices, adds, limited } => {
                let what = if limited { if adds { "It joins as a server: it gets only what you send to it." } else { "This device joins as a server: it gets only what you send to it." } } else { "They will share the clipboard, passwords included." };
                eprintln!("\n{name} ({os}) shows the same code?   {digits}\n{} devices in this network then. {what}", devices);
                let ok = yes("Pair?").await;
                c.say(&Request::Answer { yes: ok }).await?;
                if !ok { return fail(6, "not paired") }
                eprintln!("Now confirm on {name}…");
            }
            Answer::Done { name } => { eprintln!("Paired with {name}."); tokio::time::sleep(Duration::from_millis(if c.own.is_some() { 1500 } else { 0 })).await; return Ok(()) }
            Answer::Error { message, .. } => return fail(1, message),
            _ => {}
        }
    }
}

fn ago(ms: u64) -> String {
    if ms == 0 { return "never seen".into() }
    match syncliko_net::sys::wall().saturating_sub(ms) / 60_000 { 0 => "just now".into(), m @ 1..60 => format!("{m} min ago"), m @ 60..1440 => format!("{} h ago", m / 60), m => format!("{} days ago", m / 1440) }
}

fn show(d: &DeviceInfo) {
    let state = match d.state.as_str() { "connected" => "connected".into(), "overlay" => "connected, not on this network".into(), "paused" => "paused there".into(), "off" => "switched off here".into(), _ => format!("away, {}", ago(d.seen)) };
    println!("{:<24} {:<9} {state}{}{}", d.name, d.os, if d.limited { ", server" } else { "" }, d.added_by.as_ref().map_or(String::new(), |b| format!(", added by {b}")));
}

async fn run(cli: Cli) -> Result<()> {
    let paths = Paths::new();
    if let Command::Run { headless, port, name, no_discovery } = cli.command {
        let (node, listener) = daemon::start(&paths, Options { headless: headless || is_headless(), port, name, discover: !no_discovery }).await?;
        eprintln!("Syncliko runs on port {}. Received files go to {}", node.port, paths.received.display());
        let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        #[cfg(target_os = "linux")]
        tokio::spawn({
            let node = node.clone();
            async move { let _ = syncliko_desktop::sleep::watch(|asleep| { let node = node.clone(); async move { if asleep { node.sleep().await } else { node.wake() } } }).await; }
        });
        tokio::select! { _ = daemon::serve(node.clone(), listener, &paths.state, headless) => {}, _ = tokio::signal::ctrl_c() => {}, _ = term.recv() => {} }
        node.quit().await;
        daemon::remove_socket(&paths.socket);
        return Ok(());
    }
    if let Command::Service { action } = cli.command { return service(action) }
    if let Command::Updates { automatic } = cli.command { return look_for_updates(&paths, automatic.map(|a| a == "on"), cli.json).await }
    #[cfg(target_os = "linux")]
    if let Command::Agent = cli.command { return agent::run(&paths).await }
    let once = !matches!(cli.command, Command::Watch | Command::Allow { .. } | Command::Status | Command::Pause | Command::Resume);
    let mut c = Client::open(&paths, once).await?;
    let result = command(cli, &mut c).await;
    c.close().await;
    result
}

async fn command(cli: Cli, c: &mut Client) -> Result<()> {
    let json = |a: &Answer| println!("{}", serde_json::to_string(a).unwrap_or_default());
    match cli.command {
        Command::Pair { nearby, full, limited } => pairing(c, Request::Pair { nearby, limited: if full { Some(false) } else { limited.then_some(true) } }).await?,
        Command::Join { nearby: false } => {
            let invite = if io::stdin().is_terminal() { line("Paste the invite from the other device: ").await } else { read_answer().await };
            pairing(c, Request::Join { invite: Some(invite), key: None, limited: None }).await?
        }
        Command::Join { nearby: true } => {
            eprintln!("Looking for devices that are open for pairing…");
            let mut found = vec![];
            for _ in 0..30 { if let Answer::Nearby { devices } = c.ask(Request::Nearby).await? { found = devices } if !found.is_empty() { break } tokio::time::sleep(Duration::from_millis(500)).await }
            if found.is_empty() { return fail(5, "found none. Run `syncliko pair --nearby` or open “Add a device” there") }
            for (i, (_, n)) in found.iter().enumerate() { eprintln!("  {}  {n}", i + 1) }
            let n: usize = if found.len() == 1 { 1 } else { line("Which one? ").await.parse().unwrap_or(0) };
            let Some((key, _)) = found.get(n.wrapping_sub(1)) else { return fail(2, "no such number") };
            pairing(c, Request::Join { invite: None, key: Some(key.clone()), limited: None }).await?
        }
        Command::Devices | Command::Status => {
            let status = matches!(cli.command, Command::Status);
            let a = c.ask(Request::Status).await?;
            if cli.json { json(&a); return Ok(()) }
            if let Answer::Status { name, paused, limited, devices, orphans, port, .. } = a {
                if status { println!("{name}, port {port}{}{}", if limited { ", a server: gets only what is sent to it" } else { "" }, if paused { ", paused" } else { "" }) }
                if devices.is_empty() { println!("No devices yet. Add one with `syncliko pair` or `syncliko join`.") }
                devices.iter().for_each(show);
                if !orphans.is_empty() { println!("\nThese dropped out with the device that had added them. Yours? `syncliko adopt <name>`"); orphans.iter().for_each(show) }
            }
        }
        Command::Remove { device, yes: sure } => {
            let (devices, _) = c.devices().await?;
            let mut keys = vec![];
            for d in &device { match daemon::find(devices.iter(), d) { Ok(d) => keys.push(d.clone()), Err(e) => return fail(3, e) } }
            let Some(first) = keys.first().cloned() else { return fail(2, "which device?") };
            let added: Vec<_> = devices.iter().filter(|d| keys.iter().any(|k| d.added_by.as_ref() == Some(&k.name)) && !keys.iter().any(|k| k.key == d.key)).collect();
            if !added.is_empty() { eprintln!("Added by {}, and staying. Remove what isn't yours along with it:", first.name); for d in &added { eprintln!("  {} ({})", d.name, d.os) } }
            if !sure && !yes(&format!("Remove {}?", keys.iter().map(|k| k.name.as_str()).collect::<Vec<_>>().join(", "))).await { return fail(6, "") }
            c.ask(Request::Remove { keys: keys.iter().map(|k| k.key.clone()).collect() }).await?;
            tokio::time::sleep(Duration::from_millis(700)).await;
            let (left, _) = c.devices().await?;
            let deaf: Vec<_> = left.iter().filter(|d| !d.informed && !d.limited).map(|d| d.name.as_str()).collect();
            if !deaf.is_empty() { eprintln!("Haven't heard yet: {}. Until they do, they may still send copies to it.", deaf.join(", ")) }
            eprintln!("Removed. It keeps what it has received; change passwords you copied if it was stolen.");
        }
        Command::Adopt { device } => { c.ask(Request::Adopt { keys: device }).await?; }
        Command::Leave { yes: sure } => { if !sure && !yes("Leave the network? This device has to be paired again to come back.").await { return fail(6, "") } c.connected().await?; c.ask(Request::Leave).await?; tokio::time::sleep(Duration::from_millis(500)).await }
        Command::StartOver { yes: sure } => { if !sure && !yes("Forget the network? All other devices have to be paired again.").await { return fail(6, "") } c.ask(Request::StartOver).await?; }
        Command::Copy { secret, to, r#type } => {
            let mut data = vec![];
            io::stdin().lock().take(syncliko_protocol::MAX_CLIP + 1).read_to_end(&mut data)?;
            if data.is_empty() { return fail(2, "nothing to copy") }
            c.connected().await?;
            let mut watch = Client::open(&Paths::new(), false).await?;
            watch.ask(Request::Watch { desktop: false }).await?;
            let only = !to.is_empty();
            let mime = r#type.or_else(|| if data.starts_with(b"\x89PNG") { Some("image/png".into()) } else if data.starts_with(b"\xff\xd8\xff") { Some("image/jpeg".into()) } else { None });
            let a = c.ask(Request::Copy { data: encode(&data), mime, secret, to, here: false }).await?;
            if cli.json { json(&a) }
            if let Answer::Sent { devices, id } = a {
                if devices == 0 {
                    if matches!(c.ask(Request::Status).await?, Answer::Status { paused: true, .. }) {
                        if only || c.own.is_some() { return fail(5, "syncing is paused, so nothing was sent; go on with `syncliko resume`") }
                        if !cli.json && io::stderr().is_terminal() { eprintln!("Syncing is paused, so it's only on this clipboard.") }
                        return Ok(())
                    }
                    // What is meant for one device isn't kept for it.
                    if only { return fail(5, "not connected, so nothing was sent") }
                    if c.own.is_some() { return fail(5, "none of your devices is connected") }
                }
                // With this command its service ends, too, so the others have to have it by then. A big one takes as long as it takes, up to a point.
                if c.own.is_some() {
                    let all = async { let mut left = devices; while left > 0 { if matches!(watch.next().await?, Answer::Delivered { id: i, .. } if i == id) { left -= 1 } } Ok::<_, Failure>(()) };
                    if tokio::time::timeout(Duration::from_secs(10 + data.len() as u64 / 200_000), all).await.is_err() { return fail(5, "not all of them have confirmed it") }
                }
                if !cli.json && io::stderr().is_terminal() { eprintln!("{}", if devices == 0 { "Nobody is connected. It's delivered to whoever comes within 2 minutes.".into() } else { format!("Sent to {devices} device{}.", if devices == 1 { "" } else { "s" }) }) }
            }
        }
        Command::Paste { reveal, no_newline } => {
            c.connected().await?;
            if io::stderr().is_terminal() { if let Answer::Status { limited: true, .. } = c.ask(Request::Status).await? { eprintln!("Waiting for your OK on one of your devices…") } }
            let a = c.ask(Request::Paste { ask: false }).await?;
            if cli.json { json(&a); return Ok(()) }
            let Answer::Clip { clip, .. } = a else { return fail(1, "unexpected answer") };
            let data = decode(&clip.data).unwrap_or_default();
            let mut out = io::stdout().lock();
            if out.is_terminal() {
                if clip.secret && !reveal { return fail(7, "it's a secret. Pipe it to a program, or use --reveal") }
                if clip.kind == "image" { return fail(7, format!("it's an image ({}, {} KB). Redirect it to a file", clip.mime, data.len() / 1024)) }
                // Whatever was copied must not control the terminal.
                let text: String = String::from_utf8_lossy(&data).chars().map(|c| if c.is_control() && !matches!(c, '\n' | '\t') { '\u{fffd}' } else { c }).collect();
                out.write_all(text.as_bytes())?;
                if !no_newline && !text.ends_with('\n') { out.write_all(b"\n")? }
            } else { out.write_all(&data)? }
            out.flush()?;
        }
        Command::Send { file, to } => {
            c.connected().await?;
            let (devices, _) = c.devices().await?;
            let to = daemon::find(devices.iter(), &to).map_err(|e| Failure(3, e))?.key.clone();
            let paths = Paths::new();
            let mut watch = Client::open(&paths, false).await?;
            watch.ask(Request::Watch { desktop: false }).await?;
            let mut left = vec![];
            for f in file { let path = std::path::absolute(&f)?; match c.ask(Request::Send { path, to: to.clone() }).await? { Answer::Transfer { id } => left.push(id), _ => return fail(1, "unexpected answer") } }
            while !left.is_empty() {
                let a = watch.next().await?;
                let Answer::File { file: api::FileInfo { id, name, bytes, size, state, error, .. } } = &a else { continue };
                if !left.contains(id) { continue }
                if cli.json { json(&a) }
                match state.as_str() {
                    "done" => { left.retain(|i| i != id); if !cli.json { eprintln!("\r{name}: sent      ") } }
                    "failed" => return fail(1, format!("{name}: {}", error.clone().unwrap_or_default())),
                    "preparing" => if !cli.json { eprintln!("Packing {name}…") },
                    _ => if !cli.json && io::stderr().is_terminal() { eprint!("\r{name}: {} %  ", size.filter(|s| *s > 0).map_or(0, |s| bytes * 100 / s)) },
                }
            }
        }
        Command::Allow { device, no } => { c.ask(Request::Give { key: device, yes: !no, minutes: 0 }).await?; }
        Command::Watch => { c.ask(Request::Watch { desktop: false }).await?; loop { json(&c.next().await?) } }
        Command::Pause => { c.ask(Request::Pause { on: true }).await?; }
        Command::Resume => { c.ask(Request::Pause { on: false }).await?; }
        #[cfg(target_os = "linux")]
        Command::Agent => unreachable!("handled before"),
        Command::Run { .. } | Command::Service { .. } | Command::Updates { .. } => unreachable!("handled before"),
    }
    Ok(())
}

async fn look_for_updates(paths: &Paths, automatic: Option<bool>, json: bool) -> Result<()> {
    let m = match automatic {
        Some(on) => updates::Memory::change(&paths.state, |m| m.automatic = on)?,
        None => updates::check(&paths.state).await.or_else(|_| fail(5, "GitHub can't be reached"))?,
    };
    if json { println!("{}", serde_json::json!({"is": "updates", "version": updates::VERSION, "available": m.newer(), "page": m.newer().map(updates::page), "automatic": m.automatic})) }
    else if let Some(v) = m.newer() { println!("Syncliko {v} is out, this is {}: {}", updates::VERSION, updates::page(v)) }
    else if automatic.is_none() { println!("Syncliko {} is the newest.", updates::VERSION) }
    Ok(())
}

fn service(action: Service) -> Result<()> {
    let systemctl = |args: &[&str]| std::process::Command::new("systemctl").arg("--user").args(args).status().map(|s| s.success()).unwrap_or(false);
    let config = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(std::env::var_os("HOME").unwrap_or_default()).join(".config"));
    let unit = config.join("systemd/user/syncliko.service");
    match action {
        Service::Install => {
            systemctl(&["unmask", "syncliko.service"]);
            // A package brings a unit of its own.
            if !std::path::Path::new("/usr/lib/systemd/user/syncliko.service").exists() {
                std::fs::create_dir_all(unit.parent().unwrap())?;
                std::fs::write(&unit, include_str!("../../../packaging/syncliko.service").replace("/usr/bin/syncliko", &std::env::current_exe()?.display().to_string()))?;
            }
            if !systemctl(&["daemon-reload"]) || !systemctl(&["enable", "--now", "syncliko.service"]) { return fail(1, "systemd refused; run `syncliko run` yourself") }
            eprintln!("Syncliko runs now and after every login.\nOn a server, so that it runs without one: loginctl enable-linger");
        }
        Service::Remove => {
            systemctl(&["disable", "--now", "syncliko.service"]);
            let _ = std::fs::remove_file(unit);
            // The one of the package is switched on for all users; only a mask keeps it from coming back.
            if std::path::Path::new("/usr/lib/systemd/user/syncliko.service").exists() { systemctl(&["mask", "syncliko.service"]); }
            systemctl(&["daemon-reload"]);
        }
    }
    Ok(())
}
