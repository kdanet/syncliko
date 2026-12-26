//! `syncliko agent`: runs in a desktop session and connects its clipboard and notifications with the service.

use crate::api::{Answer, ClipInfo, Request, decode, encode};
use crate::{Client, Failure, Result};
use crate::daemon::Paths;
use std::collections::HashMap;
use std::time::Duration;
use syncliko_desktop::board::{Echo, Verdict, put_of};
use syncliko_desktop::{Board, notify::Notifier, tray};
use tokio::sync::mpsc;

enum Button { Clip(Box<ClipInfo>), Give(String), File(String), Open(std::path::PathBuf), Page(String) }

fn russian() -> bool { ["LC_ALL", "LC_MESSAGES", "LANG"].iter().find_map(|v| std::env::var(v).ok().filter(|v| !v.is_empty())).is_some_and(|l| l.starts_with("ru")) }
fn t(en: &str, ru: &str) -> String { if russian() { ru.into() } else { en.into() } }

pub async fn run(paths: &Paths) -> Result<()> {
    let (copies, mut copied) = mpsc::unbounded_channel();
    let board = Board::open(copies);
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
    let icon = tray::open(tray::Words { open: t("Open Syncliko", "Открыть Syncliko"), pause: t("Pause", "Приостановить"), nobody: t("No device connected", "Нет подключённых устройств"), connected: t("Connected", "Подключено") }, on_icon).await;
    let (mut echo, mut waiting) = (Echo::default(), HashMap::<u32, Button>::new());
    let (found, mut newer) = mpsc::unbounded_channel();
    // Not in a second instance.
    if std::env::var_os("SYNCLIKO_HOME").is_none() { tokio::spawn(crate::updates::watch(paths.state.clone(), found)); }
    let mut quiet = false;
    loop {
        let (Ok(mut events), Ok(mut commands)) = (Client::open(paths, false).await, Client::open(paths, false).await) else {
            if !quiet { eprintln!("Waiting for the service…"); quiet = true }
            tokio::time::sleep(Duration::from_secs(2)).await;
            continue;
        };
        quiet = false;
        events.ask(Request::Watch).await?;
        look(&icon, &mut commands).await;
        let say = async |title: String, body: String, keys: &[(&str, &str)], stays: bool| match &notifier { Some(n) => n.show(&title, &body, keys, stays).await, None => 0 };
        // Until the service stops.
        let _: Result<()> = async { loop { tokio::select! {
            e = events.next() => match e? {
                Answer::Changed => look(&icon, &mut commands).await,
                Answer::Clip { clip, apply: true } => put(&board, &mut echo, &clip),
                Answer::Offered { clip } => {
                    let text = if clip.kind == "image" { t("An image", "Картинка") } else if clip.secret { t("A secret", "Секрет") } else { String::from_utf8_lossy(&decode(&clip.data).unwrap_or_default()).chars().filter(|c| !c.is_control()).take(200).collect() };
                    let id = say(format!("{}: {}", clip.from, t("copied", "скопировано")), text, &[("take", &t("Copy", "Скопировать"))], false).await;
                    waiting.insert(id, Button::Clip(Box::new(clip)));
                }
                Answer::Asked { key, name } => {
                    let id = say(t(&format!("{name} asks for the clipboard"), &format!("{name} просит буфер обмена")), t("It gets what you copied last.", "Он получит то, что вы скопировали последним."), &[("give", &t("Give", "Дать")), ("no", &t("No", "Нет"))], true).await;
                    waiting.insert(id, Button::Give(key));
                }
                Answer::File { id, name, sending: false, state, path, error, .. } => match state.as_str() {
                    "asking" => { let n = say(t("A server wants to send a file", "Сервер хочет прислать файл"), name, &[("yes", &t("Accept", "Принять")), ("no", &t("No", "Нет"))], true).await; waiting.insert(n, Button::File(id)); }
                    "done" => { let n = say(t("File received", "Файл получен"), name, &[("open", &t("Show in folder", "Показать в папке"))], false).await; if let Some(p) = path { waiting.insert(n, Button::Open(p)); } }
                    "failed" => { say(t("File not received", "Файл не получен"), format!("{name}: {}", error.unwrap_or_default()), &[], false).await; }
                    _ => {}
                },
                Answer::Joined { name, by } => { say(t(&format!("{name} was added to your devices"), &format!("{name} добавлено к вашим устройствам")), t(&format!("By {by}. Not yours? Remove it in Syncliko."), &format!("Добавило {by}. Не ваше? Удалите его в Syncliko.")), &[], false).await; }
                Answer::Removed { by } => { say(t("This device was removed", "Это устройство удалено"), t(&format!("{by} took it out of the network. Pair it again to use it."), &format!("{by} исключило его из сети. Чтобы пользоваться им, сопрягите заново.")), &[], true).await; }
                Answer::Notice { message } => { say("Syncliko".into(), message, &[], false).await; }
                _ => {}
            },
            Some(c) = copied.recv() => match echo.check(&c) {
                Verdict::New => {
                    let r = Request::Copy { data: encode(&c.data), mime: (c.kind == "image").then(|| c.mime.clone()), secret: c.secret, to: vec![] };
                    if let Err(Failure(_, m)) = commands.ask(r).await { eprintln!("copy: {m}") }
                }
                Verdict::Echo => {}
                Verdict::Storm => { say(t("Automatic sending is off for a minute", "Автоотправка выключена на минуту"), t("Another program keeps bringing back the same copy. It may be a remote desktop or a virtual machine that shares its clipboard.", "Другая программа раз за разом возвращает ту же копию. Возможно, это удалённый рабочий стол или виртуальная машина с общим буфером."), &[], false).await; }
            },
            Some(v) = newer.recv() => {
                let id = say(t(&format!("Syncliko {v} is out"), &format!("Вышел Syncliko {v}")), t("Download it and install it over this one. Your devices stay paired.", "Скачайте и установите поверх этой версии. Сопрягать устройства заново не нужно."), &[("open", &t("Open the page", "Открыть страницу"))], false).await;
                waiting.insert(id, Button::Page(crate::updates::page(&v)));
            }
            Some(p) = icon_pressed.recv() => match p {
                tray::Pressed::Open => launch(&mut std::process::Command::new("syncliko-window")),
                tray::Pressed::Pause(on) => { let _ = commands.ask(Request::Pause { on }).await; }
            },
            Some((id, key)) = buttons.recv() => match waiting.remove(&id) {
                Some(Button::Clip(c)) if key == "take" => put(&board, &mut echo, &c),
                Some(Button::Give(k)) => { let _ = commands.ask(Request::Give { key: k, yes: key == "give" }).await; }
                Some(Button::File(f)) => { let _ = commands.ask(if key == "yes" { Request::AllowFile { id: f } } else { Request::CancelFile { id: f } }).await; }
                Some(Button::Open(p)) => show_in_folder(&p),
                Some(Button::Page(p)) => launch(std::process::Command::new("xdg-open").arg(p)),
                _ => {}
            },
        } } }.await;
        tokio::time::sleep(Duration::from_secs(1)).await;
    }
}

async fn look(icon: &Option<tray::Icon>, c: &mut Client) {
    let Some(i) = icon else { return };
    if let Ok(Answer::Status { paused, devices, .. }) = c.ask(Request::Status).await { i.show(paused, devices.iter().filter(|d| matches!(d.state.as_str(), "connected" | "overlay")).count()).await }
}

fn put(board: &Option<Board>, echo: &mut Echo, c: &ClipInfo) {
    let (Some(board), Some(data)) = (board, decode(&c.data)) else { return };
    echo.received(if c.kind == "image" { "image" } else { "text" }, &data);
    if let Some(p) = put_of(&c.kind, &c.mime, data, c.secret) {
        for (t, d) in &p.types { if t.starts_with("image/") { echo.received("image", d) } }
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
