//! Whether there is a newer Syncliko. The command line knows how to look (crates/cli/src/updates.rs), so the window needs no HTTP.

use crate::text;
use crate::words::t;
use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::Value;

/// `syncliko updates --json …`; null if it failed.
async fn ask(more: &'static [&'static str]) -> Value {
    gio::spawn_blocking(move || {
        let out = std::process::Command::new("syncliko").args(["updates", "--json"]).args(more).output().ok().filter(|o| o.status.success())?;
        serde_json::from_slice(&out.stdout).ok()
    }).await.ok().flatten().unwrap_or(Value::Null)
}

pub fn open(parent: &adw::ApplicationWindow) {
    let page = adw::PreferencesPage::new();
    let group = adw::PreferencesGroup::new();
    let state = adw::ActionRow::builder().title(format!("{} {}", t("Version", "Версия"), env!("CARGO_PKG_VERSION"))).subtitle(t("Checking…", "Проверяем…")).build();
    let download = gtk::Button::builder().label(t("Download…", "Скачать…")).valign(gtk::Align::Center).css_classes(["suggested-action"]).visible(false).build();
    state.add_suffix(&download);
    let automatic = adw::SwitchRow::builder().title(t("Check for Updates Automatically", "Проверять обновления автоматически")).subtitle(t("Once a day, on GitHub. It learns only which version asks.", "Раз в день на GitHub. Он узнаёт только, какая версия спрашивает.")).sensitive(false).build();
    group.add(&state);
    group.add(&automatic);
    page.add(&group);
    let view = adw::ToolbarView::new();
    view.add_top_bar(&adw::HeaderBar::new());
    view.set_content(Some(&page));
    adw::Dialog::builder().title(t("Updates", "Обновления")).content_width(420).child(&view).build().present(Some(parent));
    glib::spawn_future_local(glib::clone!(#[weak] parent, async move {
        let found = ask(&[]).await;
        let version = text(&found, "available");
        state.set_subtitle(&if found.is_null() { t("GitHub couldn’t be reached.", "Не удалось связаться с GitHub.").to_owned() }
            else if version.is_empty() { t("This is the newest version.", "Это самая новая версия.").into() }
            else { format!("{} {version}", t("Available:", "Доступна версия")) });
        let address = text(&found, "page").to_owned();
        download.set_visible(!address.is_empty());
        download.connect_clicked(move |_| gtk::UriLauncher::new(&address).launch(Some(&parent), gio::Cancellable::NONE, |_| {}));
        // Nothing was asked for in vain: without GitHub the switch still says what is set.
        let set = if found.is_null() { read_switch() } else { found["automatic"] != false };
        automatic.set_active(set);
        automatic.set_sensitive(true);
        automatic.connect_active_notify(|a| { let how: &[&str] = if a.is_active() { &["--automatic", "on"] } else { &["--automatic", "off"] }; glib::spawn_future_local(async move { ask(how).await; }); });
    }));
}

fn read_switch() -> bool {
    let folder = std::env::var_os("SYNCLIKO_HOME").map_or_else(|| glib::user_data_dir().join("syncliko"), Into::into);
    std::fs::read(folder.join("updates.json")).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()).is_none_or(|v| v["automatic"] != false)
}
