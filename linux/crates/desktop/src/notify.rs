//! Desktop notifications with buttons.

use futures_util::StreamExt;
use std::collections::HashMap;
use tokio::sync::mpsc;
use zbus::Variant as Value;

#[zbus::proxy(interface = "org.freedesktop.Notifications", default_service = "org.freedesktop.Notifications", default_path = "/org/freedesktop/Notifications")]
trait Notifications {
    #[allow(clippy::too_many_arguments)]
    fn notify(&self, app: &str, replaces: u32, icon: &str, summary: &str, body: &str, actions: &[&str], hints: HashMap<&str, Value<'_>>, timeout: i32) -> zbus::Result<u32>;
    #[zbus(signal)]
    fn action_invoked(&self, id: u32, action: String) -> zbus::Result<()>;
}

pub struct Notifier { proxy: NotificationsProxy<'static> }

impl Notifier {
    /// `pressed` gets the id of a notification and the key of its button.
    pub async fn new(pressed: mpsc::UnboundedSender<(u32, String)>) -> Option<Notifier> {
        let bus = zbus::Connection::session().await.ok()?;
        let proxy = NotificationsProxy::new(&bus).await.ok()?;
        let mut signals = proxy.receive_action_invoked().await.ok()?;
        tokio::spawn(async move { while let Some(s) = signals.next().await { if let Ok(a) = s.args() { if pressed.send((a.id, a.action.clone())).is_err() { return } } } });
        Some(Notifier { proxy })
    }

    /// `buttons`: key and label. `stays` until it's answered.
    pub async fn show(&self, title: &str, body: &str, buttons: &[(&str, &str)], stays: bool) -> u32 {
        let actions: Vec<&str> = buttons.iter().flat_map(|(k, l)| [*k, *l]).collect();
        // Names come from other devices, and servers read the body as markup.
        let body = body.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;");
        let hints = HashMap::from([("desktop-entry", Value::from("io.github.kdanet.Syncliko")), ("urgency", Value::from(if stays { 2u8 } else { 1u8 }))]);
        self.proxy.notify("Syncliko", 0, "io.github.kdanet.Syncliko", title, &body, &actions, hints, if stays { 0 } else { -1 }).await.unwrap_or(0)
    }
}
