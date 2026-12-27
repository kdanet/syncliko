//! The icon in the panel. KDE, Cinnamon, Xfce and Sway bars show it; GNOME does so only with an extension.

use ksni::{TrayMethods, menu::{CheckmarkItem, StandardItem}};
use tokio::sync::mpsc;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pressed { Open, Recent, Pause(bool) }

#[derive(Clone, Default)]
pub struct Words { pub open: String, pub recent: String, pub pause: String, pub nobody: String, pub connected: String }

struct Tray { words: Words, paused: bool, connected: usize, pressed: mpsc::UnboundedSender<Pressed> }

impl ksni::Tray for Tray {
    fn id(&self) -> String { "io.github.kdanet.Syncliko".into() }
    fn title(&self) -> String { "Syncliko".into() }
    fn category(&self) -> ksni::Category { ksni::Category::Communications }
    fn icon_name(&self) -> String { if self.paused { "io.github.kdanet.Syncliko-paused-symbolic" } else { "io.github.kdanet.Syncliko-symbolic" }.into() }
    fn tool_tip(&self) -> ksni::ToolTip { ksni::ToolTip { title: "Syncliko".into(), description: if self.connected == 0 { self.words.nobody.clone() } else { format!("{}: {}", self.words.connected, self.connected) }, ..Default::default() } }
    fn activate(&mut self, _x: i32, _y: i32) { let _ = self.pressed.send(Pressed::Open); }
    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        vec![
            StandardItem { label: self.words.open.clone(), activate: Box::new(|t: &mut Self| { let _ = t.pressed.send(Pressed::Open); }), ..Default::default() }.into(),
            StandardItem { label: self.words.recent.clone(), activate: Box::new(|t: &mut Self| { let _ = t.pressed.send(Pressed::Recent); }), ..Default::default() }.into(),
            CheckmarkItem { label: self.words.pause.clone(), checked: self.paused, activate: Box::new(|t: &mut Self| { t.paused = !t.paused; let _ = t.pressed.send(Pressed::Pause(t.paused)); }), ..Default::default() }.into(),
        ]
    }
}

pub struct Icon(ksni::Handle<Tray>);

/// None where nothing could show it.
pub async fn open(words: Words, pressed: mpsc::UnboundedSender<Pressed>) -> Option<Icon> { Tray { words, paused: false, connected: 0, pressed }.assume_sni_available(true).spawn().await.ok().map(Icon) }

impl Icon { pub async fn show(&self, paused: bool, connected: usize) { self.0.update(|t| (t.paused, t.connected) = (paused, connected)).await; } }
