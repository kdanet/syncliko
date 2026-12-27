//! Going to sleep and waking up, as logind announces it on the system bus. Works for a service without a session, too.

use std::future::Future;
use zbus::OwnedFd;
use futures_util::StreamExt;

#[zbus::proxy(interface = "org.freedesktop.login1.Manager", default_service = "org.freedesktop.login1", default_path = "/org/freedesktop/login1")]
trait Manager {
    fn inhibit(&self, what: &str, who: &str, why: &str, mode: &str) -> zbus::Result<OwnedFd>;
    #[zbus(signal)]
    fn prepare_for_sleep(&self, start: bool) -> zbus::Result<()>;
}

/// Calls `f(true)` before the machine sleeps, which waits for it, and `f(false)` after it woke up. Returns only if there's no logind.
pub async fn watch<F: Future<Output = ()>>(f: impl Fn(bool) -> F) -> zbus::Result<()> {
    let bus = zbus::Connection::system().await?;
    let manager = ManagerProxy::new(&bus).await?;
    let mut signals = manager.receive_prepare_for_sleep().await?;
    let delay = async || manager.inhibit("sleep", "Syncliko", "Says goodbye to your other devices", "delay").await.ok();
    let mut lock = delay().await;
    while let Some(s) = signals.next().await {
        let Ok(a) = s.args() else { continue };
        f(a.start).await;
        // Letting go of the lock lets the machine sleep.
        lock = if a.start { None } else { delay().await };
    }
    drop(lock);
    Ok(())
}
