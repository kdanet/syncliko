//! `syncliko agent`: runs in a desktop session and connects its clipboard and notifications with the service.

use crate::api::{Answer, ClipInfo, FileInfo, Request, decode, encode};
use crate::{Client, Failure, Result};
use crate::daemon::Paths;
use std::collections::HashMap;
use std::time::{Duration, Instant};
use syncliko_desktop::board::{Echo, Verdict, put_of};
use syncliko_desktop::keys::{self, Keys, Said};
use syncliko_desktop::{Board, notify::Notifier, tray};
use tokio::sync::mpsc;

enum Button { Clip(Box<ClipInfo>), Give(String), File(String), Open(std::path::PathBuf), Page(String) }

fn russian() -> bool { ["LC_ALL", "LC_MESSAGES", "LANG"].iter().find_map(|v| std::env::var(v).ok().filter(|v| !v.is_empty())).is_some_and(|l| l.starts_with("ru")) }
/// The words of the service in the user's language; the window has them.
#[path = "../../window/src/known.rs"]
mod known;
fn say_known(m: &str) -> String { known::say(m, russian()) }

fn t(en: &str, ru: &str) -> String { if russian() { ru.into() } else { en.into() } }

pub async fn run(paths: &Paths) -> Result<()> {
    let (copies, mut fresh) = mpsc::unbounded_channel();
    let board = Board::open(copies);
    // When it was copied: the service may be away meanwhile.
    let (stamped, mut copied) = mpsc::unbounded_channel();
    tokio::spawn(async move { while let Some(c) = fresh.recv().await { if stamped.send((Instant::now(), c)).is_err() { return } } });
    let (said, mut keys_said) = mpsc::unbounded_channel();
    let global = Keys::open(said, t("Paste something copied lately", "Вставить недавно скопированное"));
    let mut bound = String::new();
    let (pressed, mut buttons) = mpsc::unbounded_channel();
    let notifier = Notifier::new(pressed).await;
    match &board {
        Some(b) => eprintln!("Clipboard: {}", b.name),
        None => {
            eprintln!("This desktop doesn't let programs in the background use the clipboard");
            if let Some(n) = &notifier { n.show(&t("Syncliko can’t reach the clipboard", "Syncliko не может работать с буфером"), &t("This desktop doesn’t allow it in the background. Use `syncliko copy` and `syncliko paste`.", "Эта среда не разрешает доступ в фоне. Используйте `syncliko copy` и `syncliko paste`."), &[], false).await; }
        }
    }
    let (on_icon, mut icon_pressed) = mpsc::unbounded_channel();
    let icon = tray::open(tray::Words { open: t("Open Syncliko", "Открыть Syncliko"), recent: t("Recent…", "Недавние…"), pause: t("Pause", "Приостановить"), nobody: t("No device connected", "Нет подключённых устройств"), connected: t("Connected", "Подключено") }, on_icon).await;
    let (mut echo, mut waiting) = (Echo::default(), HashMap::<u32, Button>::new());
    let (found, mut newer) = mpsc::unbounded_channel();
    // Not in a second instance.
    if std::env::var_os("SYNCLIKO_HOME").is_none() { tokio::spawn(crate::updates::watch(paths.state.clone(), found)); }
    let mut quiet = false;
    let program = std::env::current_exe()?;
    loop {
        renew(&program);
        let (Ok(mut events), Ok(mut commands)) = (Client::open(paths, false).await, Client::open(paths, false).await) else {
            if !quiet { eprintln!("Waiting for the service…"); quiet = true }
            tokio::time::sleep(Duration::from_secs(2)).await;
            continue;
        };
        quiet = false;
        // A second one would send everything twice.
        if let Err(Failure(8, _)) = events.ask(Request::Watch { desktop: true }).await { eprintln!("The agent of this session runs already"); return Ok(()) }
        look(&icon, &mut commands).await;
        bind(&global, &mut bound, &mut commands).await;
        // What was copied while the service was away counts only if it's still the last thing, and new.
        while copied.len() > 1 { let _ = copied.try_recv(); }
        let say = async |title: String, body: String, keys: &[(&str, &str)], stays: bool| match &notifier { Some(n) => n.show(&title, &body, keys, stays).await, None => 0 };
        // Until the service stops.
        let _: Result<()> = async { loop { tokio::select! {
            e = events.next() => match e? {
                Answer::Changed => look(&icon, &mut commands).await,
                // Not over something copied here while this one was on its way.
                Answer::Clip { clip, apply: true } => if copied.is_empty() { put(&board, &mut echo, &clip) },
                Answer::Put { clip, paste } => {
                    put(&board, &mut echo, &clip);
                    if paste && !tokio::task::spawn_blocking(keys::paste).await.unwrap_or(false) { say(t("Copied", "Скопировано"), t("Press Ctrl+V to paste.", "Нажмите Ctrl+V, чтобы вставить."), &[], false).await; }
                }
                Answer::RecentChanged => bind(&global, &mut bound, &mut commands).await,
                Answer::Offered { clip } => {
                    let text = if clip.kind == "image" { t("An image", "Картинка") } else if clip.secret { t("A secret", "Секрет") } else { String::from_utf8_lossy(&decode(&clip.data).unwrap_or_default()).chars().filter(|c| !c.is_control()).take(200).collect() };
                    let id = say(format!("{}: {}", clip.from, t("copied", "скопировано")), text, &[("take", &t("Copy", "Скопировать"))], false).await;
                    waiting.insert(id, Button::Clip(Box::new(clip)));
                }
                Answer::Asked { key, name } => {
                    let id = say(t(&format!("{name} asks for the clipboard"), &format!("{name} просит буфер обмена")), t("It gets what you copied last.", "Он получит то, что вы скопировали последним."), &[("give", &t("Give", "Дать")), ("ten", &t("For 10 Minutes", "На 10 минут")), ("no", &t("No", "Нет"))], true).await;
                    waiting.insert(id, Button::Give(key));
                }
                Answer::File { file: FileInfo { id, name, sending: false, state, path, error, .. } } => match state.as_str() {
                    "asking" => { let n = say(t("A server wants to send a file", "Сервер хочет прислать файл"), name, &[("yes", &t("Accept", "Принять")), ("no", &t("No", "Нет"))], true).await; waiting.insert(n, Button::File(id)); }
                    "done" => { let n = say(t("File received", "Файл получен"), name, &[("open", &t("Show in folder", "Показать в папке"))], false).await; if let Some(p) = path { waiting.insert(n, Button::Open(p)); } }
                    "failed" if error.as_deref() != Some("cancelled") => { say(t("File not received", "Файл не получен"), format!("{name}: {}", say_known(&error.unwrap_or_default())), &[], false).await; }
                    _ => {}
                },
                Answer::Joined { name, by } => { say(t(&format!("{name} was added to your devices"), &format!("{name} добавлено к вашим устройствам")), t(&format!("By {by}. Not yours? Remove it in Syncliko."), &format!("Добавило {by}. Не ваше? Удалите его в Syncliko.")), &[], false).await; }
                Answer::Removed { by } => { say(t("This device was removed", "Это устройство удалено"), t(&format!("{by} took it out of the network. Pair it again to use it."), &format!("{by} исключило его из сети. Чтобы пользоваться им, сопрягите заново.")), &[], true).await; }
                Answer::Notice { message } => { say("Syncliko".into(), say_known(&message), &[], false).await; }
                _ => {}
            },
            Some((at, c)) = copied.recv() => if at.elapsed() < Duration::from_secs(10) { match echo.check(&c) {
                Verdict::New => {
                    let r = Request::Copy { data: encode(&c.data), mime: (c.kind == "image").then(|| c.mime.clone()), secret: c.secret, to: vec![], here: true };
                    if let Err(Failure(_, m)) = commands.ask(r).await { eprintln!("copy: {m}") }
                }
                Verdict::Echo => {}
                Verdict::Storm => { say(t("Automatic sending is off for a minute", "Автоотправка выключена на минуту"), t("Another program keeps bringing back the same copy. It may be a remote desktop or a virtual machine that shares its clipboard.", "Другая программа раз за разом возвращает ту же копию. Возможно, это удалённый рабочий стол или виртуальная машина с общим буфером."), &[], false).await; }
            } },
            Some(v) = newer.recv() => {
                let id = say(t(&format!("Syncliko {v} is out"), &format!("Вышел Syncliko {v}")), t("Download it and install it over this one. Your devices stay paired.", "Скачайте и установите поверх этой версии. Сопрягать устройства заново не нужно."), &[("open", &t("Open the page", "Открыть страницу"))], false).await;
                waiting.insert(id, Button::Page(crate::updates::page(&v)));
            }
            Some(p) = icon_pressed.recv() => match p {
                tray::Pressed::Open => launch(&mut std::process::Command::new("syncliko-window")),
                tray::Pressed::Recent => launch(std::process::Command::new("syncliko-window").arg("--recent")),
                tray::Pressed::Pause(on) => { let _ = commands.ask(Request::Pause { on }).await; }
            },
            Some(s) = keys_said.recv() => match s {
                Said::Pressed(token) => launch(std::process::Command::new("syncliko-window").arg("--recent").envs(token)),
                Said::Refused(refused) => { let _ = commands.ask(Request::Keep { limit: None, hides: None, shortcut: None, refused: Some(refused) }).await; }
            },
            Some((id, key)) = buttons.recv() => match waiting.remove(&id) {
                // From here on it's like any other copy: the service puts it here and sends it on.
                Some(Button::Clip(c)) if key == "take" => { let _ = commands.ask(Request::Copy { data: c.data, mime: (c.kind == "image").then_some(c.mime), secret: c.secret, to: vec![], here: false }).await; }
                Some(Button::Give(k)) => { let _ = commands.ask(Request::Give { key: k, yes: key != "no", minutes: if key == "ten" { 10 } else { 0 } }).await; }
                Some(Button::File(f)) => { let _ = commands.ask(if key == "yes" { Request::AllowFile { id: f } } else { Request::CancelFile { id: f } }).await; }
                Some(Button::Open(p)) => show_in_folder(&p),
                Some(Button::Page(p)) => launch(std::process::Command::new("xdg-open").arg(p)),
                _ => {}
            },
        } } }.await;
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

/// After an update the old program still runs. When the service starts anew, so does this one; and with the package it goes.
fn renew(program: &std::path::Path) {
    if !std::fs::read_link("/proc/self/exe").is_ok_and(|p| p.to_string_lossy().ends_with(" (deleted)")) { return }
    if !program.exists() { std::process::exit(0) }
    eprintln!("Updated: {}", std::os::unix::process::CommandExt::exec(std::process::Command::new(program).arg("agent")));
}

/// Asks the desktop for the keys that are set.
async fn bind(keys: &Option<Keys>, bound: &mut String, c: &mut Client) {
    let Some(k) = keys else { return };
    let Ok(Answer::Recent { shortcut, .. }) = c.ask(Request::Recent { search: String::new() }).await else { return };
    // On Wayland the desktop asks the user whether we may have them. Not before anybody has asked for it.
    let wanted = if shortcut != "auto" { shortcut } else if keys::is_x11() { "Ctrl+Alt+V".into() } else { String::new() };
    if wanted != *bound { k.set(&wanted); *bound = wanted }
}

async fn look(icon: &Option<tray::Icon>, c: &mut Client) {
    let Some(i) = icon else { return };
    if let Ok(Answer::Status { paused, devices, .. }) = c.ask(Request::Status).await { i.show(paused, devices.iter().filter(|d| matches!(d.state.as_str(), "connected" | "overlay")).count()).await }
}

fn put(board: &Option<Board>, echo: &mut Echo, c: &ClipInfo) {
    let (Some(board), Some(data)) = (board, decode(&c.data)) else { return };
    if let Some(p) = put_of(&c.kind, &c.mime, data, c.secret) {
        echo.received(p.types.iter().map(|(t, d)| (if t.starts_with("image/") { "image" } else { "text" }, &d[..])));
        board.put(p)
    }
}

/// The name of a file comes from another device: it is an argument here, never part of a command line.
fn show_in_folder(path: &std::path::Path) {
    if let Some(folder) = path.parent() { launch(std::process::Command::new("xdg-open").arg(folder)); }
}

/// Starts a program and forgets about it.
fn launch(c: &mut std::process::Command) {
    let null = std::process::Stdio::null;
    if let Ok(mut child) = c.stdin(null()).stdout(null()).stderr(null()).spawn() { std::thread::spawn(move || child.wait()); }
}
