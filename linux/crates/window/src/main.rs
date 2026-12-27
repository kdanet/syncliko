//! The Syncliko window: your devices, adding and removing them, files on their way, and what was copied lately.

mod known;
mod pairing;
mod recent;
mod service;
mod updates;
mod verify;
mod words;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use words::{ago, t};

pub const ID: &str = "io.github.kdanet.Syncliko";

fn main() -> glib::ExitCode {
    let app = adw::Application::builder().application_id(ID).flags(gio::ApplicationFlags::HANDLES_OPEN).build();
    app.add_main_option("recent", glib::Char::from(0), glib::OptionFlags::NONE, glib::OptionArg::None, t("Show what was copied lately, to paste it", "Показать недавние копии для вставки"), None);
    let panel: Rc<RefCell<Option<Rc<recent::Panel>>>> = Rc::default();
    let quick = gio::SimpleAction::new("recent", None);
    quick.connect_activate(glib::clone!(#[weak] app, #[strong] panel, move |_, _| {
        let open = panel.borrow().clone().filter(|p| p.window.is_visible());
        match open { Some(p) => p.again(), None => { style(); *panel.borrow_mut() = Some(recent::Panel::open(&app)) } }
    }));
    app.add_action(&quick);
    // Only the panel this time. If Syncliko's window is there already, that one shows it.
    let wants_panel = Rc::new(Cell::new(false));
    app.connect_handle_local_options(glib::clone!(#[strong] wants_panel, move |app, given| {
        if !given.contains("recent") { return std::ops::ControlFlow::Continue(()) }
        if app.register(gio::Cancellable::NONE).is_ok() && app.is_remote() { app.activate_action("recent", None); return std::ops::ControlFlow::Break(glib::ExitCode::SUCCESS) }
        wants_panel.set(true);
        std::ops::ControlFlow::Continue(())
    }));
    let main: Rc<RefCell<Option<Rc<Main>>>> = Rc::default();
    let show = move |app: &adw::Application| {
        let me = main.borrow().clone().filter(|m| m.window.is_visible()).unwrap_or_else(|| Main::open(app));
        me.window.present();
        *main.borrow_mut() = Some(me.clone());
        me
    };
    app.connect_activate(glib::clone!(#[strong] show, move |app| if wants_panel.take() { app.activate_action("recent", None) } else { show(app); }));
    // From a file manager: whom to send these to?
    app.connect_open(move |app, files, _| show(app).offer(files.iter().filter_map(|f| f.path()).collect()));
    app.run()
}

fn style() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let css = gtk::CssProvider::new();
        css.load_from_string(recent::STYLE);
        if let Some(d) = gtk::gdk::Display::default() { gtk::style_context_add_provider_for_display(&d, &css, gtk::STYLE_PROVIDER_PRIORITY_APPLICATION) }
    });
}

/// A file in the list. Progress comes ten times a second, so its row stays and only its text changes.
struct FileRow { file: Value, row: adw::ActionRow }

struct Main { window: adw::ApplicationWindow, toasts: adw::ToastOverlay, content: adw::Bin, stack: adw::ViewStack, recent: std::cell::OnceCell<Rc<recent::Recent>>, pause: gtk::ToggleButton, files: RefCell<Vec<FileRow>>, list: gtk::ListBox, status: RefCell<Value>, /** What the page shows, to leave it alone while that is the same. */ shown: RefCell<String> }

fn state_of(d: &Value) -> String {
    let state = match text(d, "state") {
        "connected" => t("Connected", "Подключено").to_owned(),
        "overlay" => t("Connected from another network", "Подключено из другой сети").into(),
        "paused" => t("Paused there", "На нём пауза").into(),
        "off" => t("Switched off here", "Выключено здесь").into(),
        _ => ago(d["seen"].as_u64().unwrap_or(0)),
    };
    if d["limited"] == true { format!("{state} · {}", t("gets only what you send it", "получает только то, что вы ему отправите")) } else { state }
}

/// What a file is doing, and with whom.
fn line(f: &Value) -> String {
    let sending = f["sending"] == true;
    let what = match text(f, "state") {
        "done" => return if sending { format!("{} {}", t("Sent to", "Отправлено на"), text(f, "peerName")) } else { format!("{} {}", t("Received from", "Получено с"), text(f, "peerName")) },
        "failed" => format!("{}: {}", t("Failed", "Не удалось"), known::say(text(f, "error"), words::russian())),
        "asking" => t("A server wants to send it", "Его хочет прислать сервер").into(),
        "preparing" => t("Packing the folder…", "Упаковываем папку…").into(),
        "waiting" => t("Waiting for the device", "Ждёт устройство").into(),
        _ => { let (b, s) = (f["bytes"].as_u64().unwrap_or(0), f["size"].as_u64().unwrap_or(0)); if s > 0 { format!("{} %", b * 100 / s) } else { glib::format_size(b).into() } }
    };
    if text(f, "peerName").is_empty() { what } else { format!("{} · {what}", text(f, "peerName")) }
}

pub fn text<'a>(v: &'a Value, k: &str) -> &'a str { v[k].as_str().unwrap_or("") }

fn icon(os: &str) -> &'static str { match os { "android" | "ios" => "phone-symbolic", _ => "computer-symbolic" } }

impl Main {
    fn open(app: &adw::Application) -> Rc<Main> {
        let add = gtk::Button::builder().icon_name("list-add-symbolic").tooltip_text(t("Add a device", "Добавить устройство")).build();
        let pause = gtk::ToggleButton::builder().icon_name("media-playback-pause-symbolic").tooltip_text(t("Pause syncing", "Приостановить")).build();
        let menu = gio::Menu::new();
        menu.append(Some(t("Settings…", "Настройки…")), Some("win.settings"));
        menu.append(Some(t("Leave the network…", "Выйти из сети…")), Some("win.leave"));
        menu.append(Some(t("Start a new network…", "Начать сеть заново…")), Some("win.restart"));
        menu.append(Some(t("Updates…", "Обновления…")), Some("win.updates"));
        menu.append(Some(t("About Syncliko", "О Syncliko")), Some("win.about"));
        let more = gtk::MenuButton::builder().icon_name("open-menu-symbolic").tooltip_text(t("Menu", "Меню")).menu_model(&menu).primary(true).build();
        let bar = adw::HeaderBar::new();
        bar.pack_start(&add);
        bar.pack_end(&more);
        bar.pack_end(&pause);
        let content = adw::Bin::new();
        let toasts = adw::ToastOverlay::new();
        style();
        let stack = adw::ViewStack::new();
        stack.add_titled_with_icon(&content, Some("devices"), t("Devices", "Устройства"), "computer-symbolic");
        toasts.set_child(Some(&stack));
        let switcher = adw::ViewSwitcher::builder().stack(&stack).policy(adw::ViewSwitcherPolicy::Wide).build();
        bar.set_title_widget(Some(&switcher));
        let below = adw::ViewSwitcherBar::builder().stack(&stack).build();
        let view = adw::ToolbarView::new();
        view.add_top_bar(&bar);
        view.set_content(Some(&toasts));
        let window = adw::ApplicationWindow::builder().application(app).title("Syncliko").default_width(540).default_height(600).width_request(340).height_request(300).content(&view).build();
        view.add_bottom_bar(&below);
        // Too narrow for both beside the buttons: then they are at the bottom.
        let narrow = adw::Breakpoint::new(adw::BreakpointCondition::new_length(adw::BreakpointConditionLengthType::MaxWidth, 520.0, adw::LengthUnit::Sp));
        narrow.add_setter(&below, "reveal", Some(&true.to_value()));
        narrow.add_setter(&bar, "title-widget", Some(&adw::WindowTitle::new("Syncliko", "").to_value()));
        window.add_breakpoint(narrow);
        let list = gtk::ListBox::builder().selection_mode(gtk::SelectionMode::None).css_classes(["boxed-list"]).build();
        let me = Rc::new(Main { window, toasts, content, stack, recent: std::cell::OnceCell::new(), pause, files: RefCell::default(), list, status: RefCell::new(Value::Null), shown: RefCell::default() });
        let clips = recent::Recent::new(false, glib::clone!(#[weak] me, move |d| match d { recent::Done::Pick { id, .. } => me.copy(id), recent::Done::Failed(why) => me.toast(&why) }));
        me.stack.add_titled_with_icon(&clips.root, Some("recent"), t("Recent", "Недавние"), "edit-paste-symbolic");
        clips.refresh(false);
        let _ = me.recent.set(clips);
        add.connect_clicked(glib::clone!(#[strong] me, move |_| pairing::open(&me.window)));
        me.pause.connect_clicked(glib::clone!(#[strong] me, move |b| me.tell(json!({"do": "pause", "on": b.is_active()}))));
        me.action("leave", |me| me.confirm(t("Leave the network?", "Выйти из сети?"), t("This device stops sharing the clipboard. To come back it has to be paired again.", "Общий буфер на этом устройстве выключится. Чтобы вернуться, его нужно сопрячь заново."), t("Leave", "Выйти"), json!({"do": "leave"})));
        me.action("restart", |me| me.confirm(t("Start a new network?", "Начать сеть заново?"), t("All other devices have to be paired again. Do this if somebody else controls one of them.", "Остальные устройства придётся сопрячь заново. Это нужно, если одним из них распоряжается кто-то другой."), t("Start Over", "Начать заново"), json!({"do": "startOver"})));
        me.action("settings", |me| recent::settings(&me.window));
        me.action("find", |me| { me.stack.set_visible_child_name("recent"); if let Some(r) = me.recent.get() { r.focus_search() } });
        me.action("undo", |me| if me.stack.visible_child_name().as_deref() == Some("recent") { if let Some(r) = me.recent.get() { r.undo() } });
        app.set_accels_for_action("win.find", &["<Control>f"]);
        app.set_accels_for_action("win.undo", &["<Control>z"]);
        me.action("updates", |me| updates::open(&me.window));
        me.action("about", |me| adw::AboutDialog::builder().application_name("Syncliko").application_icon(ID).version(env!("CARGO_PKG_VERSION")).developer_name("Danil Kuksenok").license_type(gtk::License::MitX11).website("https://kdanet.github.io/syncliko/").build().present(Some(&me.window)));
        me.window.present();
        #[cfg(debug_assertions)]
        match std::env::var("SYNCLIKO_SHOW").as_deref() { Ok("updates") => updates::open(&me.window), Ok("recent") => me.stack.set_visible_child_name("recent"), Ok("settings") => recent::settings(&me.window), Ok("main") => {} Ok(_) => pairing::open(&me.window), _ => {} }
        glib::spawn_future_local(me.clone().follow());
        me
    }

    fn action(self: &Rc<Self>, name: &str, f: impl Fn(&Rc<Self>) + 'static) {
        let a = gio::SimpleAction::new(name, None);
        a.connect_activate(glib::clone!(#[strong(rename_to = me)] self, move |_, _| f(&me)));
        self.window.add_action(&a);
    }

    fn toast(&self, m: &str) { self.toasts.add_toast(adw::Toast::new(&glib::markup_escape_text(m))) }

    fn tell(self: &Rc<Self>, request: Value) {
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            let a = service::ask(request).await;
            if text(&a, "is") == "error" { me.fail(&a) }
            me.refresh().await;
        }));
    }

    fn fail(&self, a: &Value) { self.toast(&known::say(text(a, "message"), words::russian())) }

    fn copy(self: &Rc<Self>, id: String) {
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            let a = service::ask(json!({"do": "pick", "id": id})).await;
            if text(&a, "is") == "error" { me.fail(&a) } else { me.toast(t("Copied", "Скопировано")) }
        }));
    }

    fn confirm(self: &Rc<Self>, title: &str, body: &str, button: &str, request: Value) {
        let d = adw::AlertDialog::new(Some(title), Some(body));
        d.add_responses(&[("cancel", t("Cancel", "Отмена")), ("yes", button)]);
        d.set_response_appearance("yes", adw::ResponseAppearance::Destructive);
        d.connect_response(Some("yes"), glib::clone!(#[strong(rename_to = me)] self, move |_, _| me.tell(request.clone())));
        d.present(Some(&self.window));
    }

    /// Follows the service for as long as the window lives, also over its restarts.
    async fn follow(self: Rc<Self>) {
        loop {
            let (_open, events) = service::talk(json!({"do": "watch"}));
            while let Ok(e) = events.recv().await {
                match text(&e, "is") {
                    "error" => { self.stopped(); break }
                    "file" => self.file(e),
                    "clip" | "offered" | "delivered" | "put" | "refused" => {}
                    "recentChanged" => if let Some(r) = self.recent.get() { r.refresh(false) },
                    "notice" => self.toast(&known::say(text(&e, "message"), words::russian())),
                    // The first answer, too: from here on nothing gets lost.
                    _ => { self.refresh().await; self.load_files().await; if let Some(r) = self.recent.get() { r.refresh(false) } }
                }
            }
            self.stopped();
            glib::timeout_future_seconds(2).await;
        }
    }

    /// The service is away. Nothing starts it but the button: somebody may have stopped it on purpose.
    fn stopped(self: &Rc<Self>) {
        self.shown.borrow_mut().clear();
        *self.status.borrow_mut() = Value::Null;
        let b = gtk::Button::builder().label(t("Try Again", "Попробовать снова")).halign(gtk::Align::Center).css_classes(["pill", "suggested-action"]).build();
        b.connect_clicked(|_| service::try_again());
        self.content.set_child(Some(&adw::StatusPage::builder().icon_name("network-offline-symbolic").title(t("Syncliko isn’t running", "Syncliko не запущен")).description(t("Your devices get nothing from here until it does.", "Пока он не работает, ваши устройства ничего отсюда не получают.")).child(&b).build()));
    }

    async fn load_files(self: &Rc<Self>) {
        let a = service::ask(json!({"do": "files"})).await;
        let Some(all) = a["files"].as_array() else { return };
        self.list.remove_all();
        self.files.borrow_mut().clear();
        for f in all { let row = self.transfer(f); self.list.append(&row); self.files.borrow_mut().push(FileRow { file: f.clone(), row }) }
        self.show();
    }

    /// The newest is at the top, as in the list of the service.
    fn file(self: &Rc<Self>, f: Value) {
        let mut files = self.files.borrow_mut();
        let at = files.iter().position(|o| o.file["id"] == f["id"]);
        if let Some(o) = at.map(|i| &mut files[i]) {
            if o.file["state"] == f["state"] { o.row.set_subtitle(&glib::markup_escape_text(&line(&f))); o.file = f; return }
            self.list.remove(&o.row);
        }
        let row = self.transfer(&f);
        self.list.insert(&row, at.map_or(0, |i| i as i32));
        match at { Some(i) => files[i] = FileRow { file: f, row }, None => files.insert(0, FileRow { file: f, row }) }
        while files.len() > 40 { if let Some(o) = files.pop() { self.list.remove(&o.row) } }
        drop(files);
        if at.is_none() { self.show() }
    }

    async fn refresh(self: &Rc<Self>) { *self.status.borrow_mut() = service::ask(json!({"do": "status"})).await; self.show() }

    fn show(self: &Rc<Self>) {
        let s = self.status.borrow().clone();
        if text(&s, "is") != "status" { return self.stopped() }
        self.pause.set_active(s["paused"] == true);
        if s["desktop"] == false { service::start_agent() }
        let none = vec![];
        let (devices, orphans) = (s["devices"].as_array().unwrap_or(&none), s["orphans"].as_array().unwrap_or(&none));
        // Building the page anew takes the focus, the place in the list and an open menu away. So only if it would look different.
        let what = format!("{:?}", (&s["name"], &s["paused"], self.files.borrow().is_empty(), orphans, devices.iter().map(|d| (state_of(d), &d["key"], &d["name"], &d["os"], &d["on"], &d["limited"])).collect::<Vec<_>>()));
        if *self.shown.borrow() == what { return }
        *self.shown.borrow_mut() = what;
        if let Some(p) = self.list.parent().and_downcast::<gtk::Box>() { p.remove(&self.list) }
        if devices.is_empty() && orphans.is_empty() && self.files.borrow().is_empty() {
            let b = gtk::Button::builder().label(t("Add a Device", "Добавить устройство")).halign(gtk::Align::Center).css_classes(["pill", "suggested-action"]).build();
            b.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, move |_| pairing::open(&me.window)));
            return self.content.set_child(Some(&adw::StatusPage::builder().icon_name(ID).title(t("One clipboard for all your devices", "Один буфер для всех устройств")).description(t("Copy on one, paste on another. Without an account and without a server.", "Скопировали на одном, вставили на другом. Без аккаунта и сервера.")).child(&b).build()));
        }
        let page = adw::PreferencesPage::new();
        if s["paused"] == true { page.add(&adw::PreferencesGroup::builder().description(t("Syncing is paused on this device.", "На этом устройстве синхронизация приостановлена.")).build()) }
        let group = adw::PreferencesGroup::builder().title(t("Your devices", "Ваши устройства")).description(format!("{}: {}", t("This device", "Это устройство"), glib::markup_escape_text(text(&s, "name")))).build();
        for d in devices { group.add(&self.device(d)) }
        page.add(&group);
        if !orphans.is_empty() {
            let g = adw::PreferencesGroup::builder().title(t("Are these yours?", "Это ваши?")).description(t("They were added by a device that has been removed, and get nothing until you say so.", "Их добавило устройство, которое удалили. Пока вы не подтвердите, они ничего не получают.")).build();
            for d in orphans {
                let row = self.row(d, &format!("{} {}", t("added by", "добавило"), text(d, "addedBy")));
                let b = gtk::Button::builder().label(t("It’s Mine", "Моё")).valign(gtk::Align::Center).build();
                let key = text(d, "key").to_owned();
                b.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, move |_| { let key = key.clone(); glib::spawn_future_local(glib::clone!(#[strong] me, async move { if verify::owner().await { me.tell(json!({"do": "adopt", "keys": [key]})) } })); }));
                row.add_suffix(&b);
                g.add(&row);
            }
            page.add(&g);
        }
        if !self.files.borrow().is_empty() {
            let g = adw::PreferencesGroup::builder().title(t("Files", "Файлы")).build();
            let clear = gtk::Button::builder().label(t("Clear", "Очистить")).tooltip_text(t("Takes finished files out of the list; the files stay", "Убирает завершённые из списка, сами файлы остаются")).valign(gtk::Align::Center).css_classes(["flat"]).build();
            clear.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, move |_| me.tell(json!({"do": "forgetFiles"}))));
            g.set_header_suffix(Some(&clear));
            let b = gtk::Box::new(gtk::Orientation::Vertical, 0);
            b.append(&self.list);
            g.add(&b);
            page.add(&g);
        }
        self.content.set_child(Some(&page));
    }

    fn row(&self, d: &Value, state: &str) -> adw::ActionRow {
        let row = adw::ActionRow::builder().title(glib::markup_escape_text(text(d, "name"))).subtitle(glib::markup_escape_text(state)).build();
        row.add_prefix(&gtk::Image::from_icon_name(if d["limited"] == true { "network-server-symbolic" } else { icon(text(d, "os")) }));
        row
    }

    fn device(self: &Rc<Self>, d: &Value) -> adw::ActionRow {
        let row = self.row(d, &state_of(d));
        let menu = gtk::Popover::new();
        let list = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let item = |label: &str| { let b = gtk::Button::builder().label(label).css_classes(["flat"]).build(); if let Some(l) = b.child().and_downcast::<gtk::Label>() { l.set_xalign(0.0) } list.append(&b); b };
        let (send, folder, switch, remove) = (item(t("Send Files…", "Отправить файлы…")), item(t("Send a Folder…", "Отправить папку…")), item(if d["on"] == true { t("Don’t Share from Here", "Не делиться отсюда") } else { t("Share Again", "Снова делиться") }), item(t("Remove…", "Удалить…")));
        menu.set_child(Some(&list));
        let (key, name, on) = (text(d, "key").to_owned(), text(d, "name").to_owned(), d["on"] == true);
        send.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, #[strong] key, #[weak] menu, move |_| { menu.popdown(); me.send(key.clone(), false) }));
        folder.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, #[strong] key, #[weak] menu, move |_| { menu.popdown(); me.send(key.clone(), true) }));
        switch.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, #[strong] key, #[weak] menu, move |_| { menu.popdown(); me.tell(json!({"do": "switch", "key": key, "on": !on})) }));
        remove.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, #[weak] menu, move |_| { menu.popdown(); me.remove(key.clone(), name.clone()) }));
        let drop = gtk::DropTarget::new(gtk::gdk::FileList::static_type(), gtk::gdk::DragAction::COPY);
        drop.connect_drop(glib::clone!(#[strong(rename_to = me)] self, #[strong(rename_to = to)] text(d, "key").to_owned(), move |_, v, _, _| {
            let Ok(files) = v.get::<gtk::gdk::FileList>() else { return false };
            me.send_all(&files.files().iter().filter_map(|f| f.path()).collect::<Vec<_>>(), &to);
            true
        }));
        row.add_controller(drop);
        row.add_suffix(&gtk::MenuButton::builder().icon_name("view-more-symbolic").tooltip_text(t("More", "Ещё")).valign(gtk::Align::Center).css_classes(["flat"]).popover(&menu).build());
        row
    }

    /// Files that came without a device to send them to.
    fn offer(self: &Rc<Self>, files: Vec<std::path::PathBuf>) {
        if files.is_empty() { return }
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            me.refresh().await;
            let devices: Vec<Value> = me.status.borrow()["devices"].as_array().cloned().unwrap_or_default();
            if devices.is_empty() { return me.toast(t("Add a device first", "Сначала добавьте устройство")) }
            if let [one] = &devices[..] { return me.send_all(&files, text(one, "key")) }
            let names: Vec<String> = files.iter().filter_map(|f| Some(f.file_name()?.to_string_lossy().into_owned())).collect();
            let d = adw::AlertDialog::new(Some(t("Send to which device?", "На какое устройство отправить?")), Some(&if names.len() > 3 { format!("{}… ({})", names[..3].join(", "), names.len()) } else { names.join(", ") }));
            let list = gtk::ListBox::builder().selection_mode(gtk::SelectionMode::None).css_classes(["boxed-list"]).build();
            for o in &devices {
                let row = me.row(o, if matches!(text(o, "state"), "connected" | "overlay" | "paused") { t("Connected", "Подключено") } else { t("Goes when it’s back", "Уйдёт, когда появится") });
                row.set_activatable(true);
                let key = text(o, "key").to_owned();
                row.connect_activated(glib::clone!(#[strong] me, #[strong] files, #[weak] d, move |_| { me.send_all(&files, &key); d.close(); }));
                list.append(&row);
            }
            d.set_extra_child(Some(&list));
            d.add_response("cancel", t("Cancel", "Отмена"));
            d.present(Some(&me.window));
        }));
    }

    fn send_all(self: &Rc<Self>, files: &[std::path::PathBuf], to: &str) {
        for path in files { self.tell(json!({"do": "send", "path": path, "to": to})) }
    }

    fn send(self: &Rc<Self>, to: String, folders: bool) {
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            let d = gtk::FileDialog::new();
            let chosen = if folders { d.select_multiple_folders_future(Some(&me.window)).await } else { d.open_multiple_future(Some(&me.window)).await };
            let Ok(files) = chosen else { return };
            me.send_all(&files.iter::<gio::File>().flatten().filter_map(|f| f.path()).collect::<Vec<_>>(), &to);
        }));
    }

    /// Sold and stolen are different things: what a stolen device had added is suspect.
    fn remove(self: &Rc<Self>, key: String, name: String) {
        let status = self.status.borrow().clone();
        let others: Vec<Value> = status["devices"].as_array().into_iter().flatten().filter(|d| text(d, "key") != key).cloned().collect();
        let d = adw::AlertDialog::new(Some(&format!("{} {name}?", t("Remove", "Удалить"))), Some(t("It keeps what it has already received. If it is in another network too, for example at work, remove it there as well.", "Полученное раньше на нём останется. Если оно есть и в другой сети, например рабочей, удалите его и там.")));
        d.add_responses(&[("cancel", t("Cancel", "Отмена")), ("sold", t("No Longer Used", "Больше не пользуюсь")), ("lost", t("Lost or Stolen…", "Потеряно или украдено…"))]);
        d.set_response_appearance("lost", adw::ResponseAppearance::Destructive);
        d.connect_response(None, glib::clone!(#[strong(rename_to = me)] self, move |_, r| match r {
            "sold" => me.removed(vec![key.clone()]),
            "lost" => me.lost(key.clone(), &name, &others),
            _ => {}
        }));
        d.present(Some(&self.window));
    }

    fn lost(self: &Rc<Self>, key: String, name: &str, others: &[Value]) {
        if others.is_empty() { return self.removed(vec![key]) }
        let d = adw::AlertDialog::new(Some(t("Which of these are yours?", "Какие из них ваши?")), Some(t("Whoever has the device may have added others. What you don’t tick is removed too. Change the passwords you have copied lately.", "Тот, у кого устройство, мог добавить другие. Неотмеченные тоже будут удалены. Смените пароли, которые недавно копировали.")));
        let list = gtk::ListBox::builder().selection_mode(gtk::SelectionMode::None).css_classes(["boxed-list"]).build();
        // What came through the lost one, or through something that did, has to be ticked by hand.
        let mut suspects = vec![name];
        while let Some(o) = others.iter().find(|o| o["addedBy"].as_str().is_some_and(|b| suspects.contains(&b)) && !suspects.contains(&text(o, "name"))) { suspects.push(text(o, "name")) }
        let ticks: Vec<(String, gtk::CheckButton)> = others.iter().map(|o| {
            let by = o["addedBy"].as_str();
            let row = adw::ActionRow::builder().title(glib::markup_escape_text(text(o, "name"))).subtitle(glib::markup_escape_text(&by.map_or(String::new(), |b| format!("{} {b}", t("added by", "добавило"))))).build();
            let tick = gtk::CheckButton::builder().active(by.is_none_or(|b| !suspects.contains(&b))).valign(gtk::Align::Center).build();
            row.add_prefix(&tick);
            row.set_activatable_widget(Some(&tick));
            list.append(&row);
            (text(o, "key").to_owned(), tick)
        }).collect();
        d.set_extra_child(Some(&list));
        d.add_responses(&[("cancel", t("Cancel", "Отмена")), ("remove", t("Remove", "Удалить"))]);
        d.set_response_appearance("remove", adw::ResponseAppearance::Destructive);
        d.connect_response(Some("remove"), glib::clone!(#[strong(rename_to = me)] self, move |_, _| {
            let mut all = vec![key.clone()];
            all.extend(ticks.iter().filter(|(_, t)| !t.is_active()).map(|(k, _)| k.clone()));
            me.removed(all)
        }));
        d.present(Some(&self.window));
    }

    fn removed(self: &Rc<Self>, keys: Vec<String>) {
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            if !verify::owner().await { return }
            let a = service::ask(json!({"do": "remove", "keys": keys})).await;
            if text(&a, "is") == "error" { return me.fail(&a) }
            glib::timeout_future_seconds(1).await;
            me.refresh().await;
            let deaf: Vec<String> = me.status.borrow()["devices"].as_array().into_iter().flatten().filter(|d| d["informed"] != true && d["limited"] != true).map(|d| text(d, "name").to_owned()).collect();
            if deaf.is_empty() { me.toast(t("Removed. All devices know.", "Удалено. Все устройства знают.")) }
            else { me.toast(&format!("{}: {}", t("Removed. Still to hear of it", "Удалено. Ещё не знают"), deaf.join(", "))) }
        }));
    }

    fn transfer(self: &Rc<Self>, f: &Value) -> adw::ActionRow {
        let (state, sending, id) = (text(f, "state"), f["sending"] == true, text(f, "id").to_owned());
        let row = adw::ActionRow::builder().title(glib::markup_escape_text(text(f, "name"))).subtitle(glib::markup_escape_text(&line(f))).build();
        row.add_prefix(&gtk::Image::from_icon_name(if sending { "send-to-symbolic" } else { "folder-download-symbolic" }));
        let button = |label: &str, request: Value| { let b = gtk::Button::builder().label(label).valign(gtk::Align::Center).build(); b.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, move |_| me.tell(request.clone()))); row.add_suffix(&b) };
        if state == "asking" { button(t("Accept", "Принять"), json!({"do": "allowFile", "id": id})) }
        if matches!(state, "preparing" | "asking" | "waiting" | "moving") { button(t("Cancel", "Отмена"), json!({"do": "cancelFile", "id": id})) }
        if sending && state == "failed" { if let Some(p) = f["path"].as_str() { button(t("Send Again", "Отправить снова"), json!({"do": "send", "path": p, "to": f["peer"]})) } }
        if matches!(state, "done" | "failed") { if let Some(p) = f["path"].as_str().filter(|p| std::path::Path::new(p).exists()).map(str::to_owned) {
            let b = gtk::Button::builder().icon_name("folder-open-symbolic").tooltip_text(t("Show in Folder", "Показать в папке")).valign(gtk::Align::Center).css_classes(["flat"]).build();
            b.connect_clicked(glib::clone!(#[strong(rename_to = me)] self, move |_| gtk::FileLauncher::new(Some(&gio::File::for_path(&p))).open_containing_folder(Some(&me.window), gio::Cancellable::NONE, |_| {})));
            row.add_suffix(&b);
        } }
        row
    }
}
