//! The keys for quick paste, in any program: grabbed on X11, through the desktop's portal on Wayland (KDE, Hyprland, GNOME). Sway and others have neither;
//! there the user binds `syncliko-window --recent` in the settings of the desktop.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;
use futures_util::StreamExt;
use tokio::sync::mpsc;
use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::xproto::*;
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{COPY_DEPTH_FROM_PARENT, CURRENT_TIME};
use zbus::{ObjectPath, OwnedObjectPath, OwnedVariant, Variant};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;

/// Whether the session itself is X11, and not only a program in it.
pub fn is_x11() -> bool { let set = |v: &str| std::env::var_os(v).is_some_and(|v| !v.is_empty()); set("DISPLAY") && !set("WAYLAND_DISPLAY") }

/// "Ctrl+Alt+V": modifiers of X11 and the letter or digit.
fn parse(keys: &str) -> Option<(u16, char)> {
    let mut all: Vec<&str> = keys.split('+').collect();
    let key = all.pop().and_then(|k| { let mut c = k.chars(); c.next().filter(|k| c.next().is_none() && k.is_ascii_alphanumeric()) })?;
    let mut mask = 0;
    for m in all { mask |= u16::from(match m { "Ctrl" => ModMask::CONTROL, "Alt" => ModMask::M1, "Shift" => ModMask::SHIFT, "Super" => ModMask::M4, _ => return None }) }
    // Without one of these it would take a letter from every program.
    (mask & !u16::from(ModMask::SHIFT) != 0).then_some((mask, key.to_ascii_lowercase()))
}

pub struct Keys(Way);
enum Way { X11(X11), Portal(mpsc::UnboundedSender<Option<String>>) }

#[derive(Debug)]
pub enum Said { /** With what the window needs to come to the front, as a variable and its value. */ Pressed(Option<(&'static str, String)>), /** Whether the desktop refuses to give us the keys. */ Refused(bool) }

impl Keys {
    /// `pressed` hears each time the keys are pressed. None yet: see `set`.
    pub fn open(pressed: mpsc::UnboundedSender<Said>, about: String) -> Option<Keys> {
        if is_x11() { return X11::open(pressed).map(|x| Keys(Way::X11(x))).inspect_err(|e| eprintln!("keys: {e}")).ok() }
        std::env::var_os("WAYLAND_DISPLAY")?;
        let (wanted, rx) = mpsc::unbounded_channel();
        tokio::spawn(portal(rx, pressed, about));
        Some(Keys(Way::Portal(wanted)))
    }

    /// Empty: none.
    pub fn set(&self, keys: &str) {
        match &self.0 {
            Way::X11(x) => x.set(keys),
            Way::Portal(p) => { let _ = p.send((!keys.is_empty()).then(|| keys.to_owned())); }
        }
    }
}

// ---- X11

struct X11 { c: Arc<RustConnection>, window: Window, wanted: Arc<Mutex<String>> }

fn keycode(c: &RustConnection, key: char) -> Result<Keycode> {
    let (first, last) = (c.setup().min_keycode, c.setup().max_keycode);
    let map = c.get_keyboard_mapping(first, last - first + 1)?.reply()?;
    let per = usize::from(map.keysyms_per_keycode).max(1);
    if let Some(i) = map.keysyms.chunks(per).position(|k| k.contains(&(key as u32))) { return Ok(first + i as u8) }
    // Only a Cyrillic or Greek layout: where the key is on an ordinary keyboard.
    match key { 'v' => Ok(55), _ => Err("no such key".into()) }
}

impl X11 {
    fn open(pressed: mpsc::UnboundedSender<Said>) -> Result<X11> {
        let (c, n) = x11rb::connect(None)?;
        let (c, root) = (Arc::new(c), n);
        let root = c.setup().roots[root].root;
        let window = c.generate_id()?;
        c.create_window(COPY_DEPTH_FROM_PARENT, window, root, 0, 0, 1, 1, 0, WindowClass::INPUT_ONLY, 0, &CreateWindowAux::new())?.check()?;
        let wanted = Arc::new(Mutex::new(String::new()));
        let (shared, wants) = (c.clone(), wanted.clone());
        std::thread::spawn(move || {
            let mut grabbed: Option<(u16, Keycode)> = None;
            let mut released = 0;
            let grab = |grabbed: &mut Option<(u16, Keycode)>| {
                if let Some((mask, code)) = grabbed.take() { for m in with_locks(mask) { let _ = shared.ungrab_key(code, root, m); } }
                let keys = wants.lock().unwrap().clone();
                let Some((mask, key)) = parse(&keys) else { let _ = shared.flush(); let _ = pressed.send(Said::Refused(false)); return };
                let Ok(code) = keycode(&shared, key) else { return };
                let mut ok = true;
                for m in with_locks(mask) { ok &= shared.grab_key(true, root, m, code, GrabMode::ASYNC, GrabMode::ASYNC).is_ok_and(|g| g.check().is_ok()) }
                let _ = pressed.send(Said::Refused(!ok));
                *grabbed = Some((mask, code));
            };
            while let Ok(e) = shared.wait_for_event() {
                match e {
                    Event::KeyPress(k) => {
                        // Held down it repeats: a release and a press at the same time.
                        let repeats = std::mem::replace(&mut released, 0) == k.time;
                        if !repeats && pressed.send(Said::Pressed(Some(("DESKTOP_STARTUP_ID", format!("syncliko-{}_TIME{}", std::process::id(), k.time))))).is_err() { return }
                    }
                    Event::KeyRelease(k) => released = k.time,
                    Event::ClientMessage(m) if m.window == window => grab(&mut grabbed),
                    Event::MappingNotify(m) if m.request != Mapping::POINTER => grab(&mut grabbed),
                    _ => {}
                }
            }
        });
        Ok(X11 { c, window, wanted })
    }

    fn set(&self, keys: &str) {
        *self.wanted.lock().unwrap() = keys.into();
        // The thread waits for events, so it gets one.
        let _ = self.c.send_event(false, self.window, EventMask::NO_EVENT, ClientMessageEvent::new(32, self.window, AtomEnum::STRING, [0u32; 5]));
        let _ = self.c.flush();
    }
}

/// The server compares all modifiers, Caps Lock and Num Lock included.
fn with_locks(mask: u16) -> [ModMask; 4] { let (caps, num) = (u16::from(ModMask::LOCK), u16::from(ModMask::M2)); [mask, mask | caps, mask | num, mask | caps | num].map(ModMask::from) }

/// Presses the keys for "paste" in the program that has the keyboard. False if this session doesn't let us (Wayland), or if somebody keeps other keys down.
/// Takes a moment, so not on a thread that others wait for.
pub fn paste() -> bool { is_x11() && try_paste().inspect_err(|e| eprintln!("paste: {e}")).unwrap_or(false) }

fn try_paste() -> Result<bool> {
    let (c, n) = x11rb::connect(None)?;
    let root = c.setup().roots[n].root;
    // The panel is closing; the window below gets the keyboard back.
    std::thread::sleep(Duration::from_millis(120));
    let held = u16::from(KeyButMask::SHIFT | KeyButMask::CONTROL | KeyButMask::MOD1 | KeyButMask::MOD4);
    let mut free = false;
    for _ in 0..50 {
        if u16::from(c.query_pointer(root)?.reply()?.mask) & held == 0 { free = true; break }
        std::thread::sleep(Duration::from_millis(20));
    }
    if !free { return Ok(false) }
    let (ctrl, shift, v) = (code_of(&c, 0xffe3)?, code_of(&c, 0xffe1)?, keycode(&c, 'v')?);
    let all: &[Keycode] = if is_terminal(&c, root).unwrap_or(false) { &[ctrl, shift, v] } else { &[ctrl, v] };
    for k in all { c.xtest_fake_input(KEY_PRESS_EVENT, *k, CURRENT_TIME, x11rb::NONE, 0, 0, 0)?; }
    for k in all.iter().rev() { c.xtest_fake_input(KEY_RELEASE_EVENT, *k, CURRENT_TIME, x11rb::NONE, 0, 0, 0)?; }
    c.sync()?;
    Ok(true)
}

fn code_of(c: &RustConnection, sym: u32) -> Result<Keycode> {
    let (first, last) = (c.setup().min_keycode, c.setup().max_keycode);
    let map = c.get_keyboard_mapping(first, last - first + 1)?.reply()?;
    map.keysyms.chunks(usize::from(map.keysyms_per_keycode).max(1)).position(|k| k.contains(&sym)).map(|i| first + i as u8).ok_or_else(|| "no such key".into())
}

/// There Ctrl+V means something else.
fn is_terminal(c: &RustConnection, root: Window) -> Result<bool> {
    let active = c.intern_atom(false, b"_NET_ACTIVE_WINDOW")?.reply()?.atom;
    let Some(w) = c.get_property(false, root, active, AtomEnum::WINDOW, 0, 1)?.reply()?.value32().and_then(|mut v| v.next()) else { return Ok(false) };
    let class = c.get_property(false, w, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 256)?.reply()?.value;
    let class = String::from_utf8_lossy(&class).to_lowercase();
    Ok(["terminal", "konsole", "kitty", "alacritty", "tilix", "terminator", "wezterm", "ptyxis", "ghostty", "kgx", "guake", "yakuake", "tilda"].iter().any(|t| class.contains(t)))
}

// ---- Wayland

#[zbus::proxy(interface = "org.freedesktop.portal.GlobalShortcuts", default_service = "org.freedesktop.portal.Desktop", default_path = "/org/freedesktop/portal/desktop")]
trait GlobalShortcuts {
    fn create_session(&self, options: HashMap<&str, Variant<'_>>) -> zbus::Result<OwnedObjectPath>;
    fn bind_shortcuts(&self, session: &ObjectPath<'_>, shortcuts: &[(&str, HashMap<&str, Variant<'_>>)], parent: &str, options: HashMap<&str, Variant<'_>>) -> zbus::Result<OwnedObjectPath>;
    #[zbus(signal)]
    fn activated(&self, session: OwnedObjectPath, id: String, at: u64, options: HashMap<String, OwnedVariant>) -> zbus::Result<()>;
}

#[zbus::proxy(interface = "org.freedesktop.portal.Request", default_service = "org.freedesktop.portal.Desktop")]
trait Request {
    #[zbus(signal)]
    fn response(&self, code: u32, results: HashMap<String, OwnedVariant>) -> zbus::Result<()>;
}

#[zbus::proxy(interface = "org.freedesktop.portal.Session", default_service = "org.freedesktop.portal.Desktop")]
trait Session { fn close(&self) -> zbus::Result<()>; }

#[zbus::proxy(interface = "org.freedesktop.host.portal.Registry", default_service = "org.freedesktop.portal.Desktop", default_path = "/org/freedesktop/portal/desktop")]
trait Registry { fn register(&self, app: &str, options: HashMap<&str, Variant<'_>>) -> zbus::Result<()>; }

/// Binds what is wanted, and binds again when that changes. The desktop asks the user the first time.
async fn portal(mut wanted: mpsc::UnboundedReceiver<Option<String>>, pressed: mpsc::UnboundedSender<Said>, about: String) {
    let mut keys = None;
    loop {
        if keys.is_none() { match wanted.recv().await { Some(k) => keys = k, None => return } continue }
        // A connection of its own for each: with it go the session and its keys.
        let bound = bind(keys.as_deref().unwrap_or(""), &pressed, &about);
        tokio::select! {
            r = bound => {
                if let Err(e) = r { eprintln!("keys: {e}"); let _ = pressed.send(Said::Refused(true)); }
                // Refused, or this desktop can't: asking again would only be a nuisance.
                match wanted.recv().await { Some(k) => keys = k, None => return }
            }
            k = wanted.recv() => match k { Some(k) => keys = k, None => return },
        }
    }
}

async fn bind(keys: &str, pressed: &mpsc::UnboundedSender<Said>, about: &str) -> Result<()> {
    let bus = zbus::Connection::session().await?;
    // Tells the portal who we are; otherwise it guesses by the systemd unit. Older ones don't have it.
    if let Ok(r) = RegistryProxy::new(&bus).await { let _ = r.register("io.github.kdanet.Syncliko", HashMap::new()).await; }
    let portal = GlobalShortcutsProxy::new(&bus).await?;
    let mut all = portal.receive_activated().await?;
    let made = ask(&bus, "create", async |token| portal.create_session(HashMap::from([("handle_token", Variant::from(token)), ("session_handle_token", Variant::from("syncliko"))])).await).await?;
    let session: String = made.get("session_handle").and_then(|v| <&str>::try_from(v).ok()).ok_or("no session")?.to_owned();
    let session = OwnedObjectPath::try_from(session)?;
    // CTRL+ALT+v, as the specification of shortcuts has it.
    let trigger = parse(keys).map(|(_, k)| { let mut t: Vec<String> = keys.split('+').map(|m| if m == "Super" { "LOGO".into() } else { m.to_uppercase() }).collect(); t.pop(); t.push(k.into()); t.join("+") }).ok_or("no such keys")?;
    ask(&bus, "bind", async |token| portal.bind_shortcuts(&session, &[("recent", HashMap::from([("description", Variant::from(about)), ("preferred_trigger", Variant::from(trigger.as_str()))]))], "", HashMap::from([("handle_token", Variant::from(token))])).await).await?;
    let _ = pressed.send(Said::Refused(false));
    while let Some(s) = all.next().await {
        let Ok(a) = s.args() else { continue };
        let token = a.options.get("activation_token").and_then(|v| <&str>::try_from(v).ok()).map(|t| ("XDG_ACTIVATION_TOKEN", t.to_owned()));
        if a.id == "recent" && pressed.send(Said::Pressed(token)).is_err() { break }
    }
    Ok(())
}

/// Portals answer by a signal at an address that is known before, so nothing is missed.
async fn ask(bus: &zbus::Connection, token: &str, call: impl AsyncFnOnce(&str) -> zbus::Result<OwnedObjectPath>) -> Result<HashMap<String, OwnedVariant>> {
    let me = bus.unique_name().ok_or("no name")?.trim_start_matches(':').replace('.', "_");
    let path = format!("/org/freedesktop/portal/desktop/request/{me}/{token}");
    let request = RequestProxy::builder(bus).path(path).build().await?;
    let mut answers = request.receive_response().await?;
    call(token).await?;
    let answer = answers.next().await.ok_or("the portal is gone")?;
    let a = answer.args()?;
    if a.code != 0 { return Err(format!("the desktop said no ({token})").into()) }
    Ok(a.results.iter().filter_map(|(k, v)| Some((k.clone(), v.try_clone().ok()?))).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_keys() {
        let ctrl_alt = u16::from(ModMask::CONTROL | ModMask::M1);
        assert_eq!(parse("Ctrl+Alt+V"), Some((ctrl_alt, 'v')));
        assert_eq!(parse("Super+Shift+1"), Some((u16::from(ModMask::M4 | ModMask::SHIFT), '1')));
        for odd in ["", "V", "Shift+V", "Ctrl+", "Ctrl+Alt+VV", "Hyper+V", "Ctrl+ю", "auto", "off"] { assert_eq!(parse(odd), None, "{odd}") }
    }
}
