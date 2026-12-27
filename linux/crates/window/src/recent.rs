//! Recent: what was copied lately, here and on the other devices. As a page of the window, where a click copies it again, and as a small panel over all
//! programs (`syncliko-window --recent`), which pastes it. The same as RecentModel on Windows.

use crate::known;
use crate::service;
use crate::text;
use crate::words::{russian, t};
use adw::prelude::*;
use gtk::{gdk, gdk_pixbuf, gio, glib, pango};
use serde_json::{Value, json};
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;

/// Characters of a text the preview shows. Laying out megabytes would take seconds.
const SHOWN: usize = 10_000;
/// The keys to choose from. Which of them another program has differs from desktop to desktop.
const KEYS: [&str; 4] = ["Ctrl+Alt+V", "Super+Alt+V", "Ctrl+Super+V", ""];

pub fn is_x11() -> bool { std::env::var_os("WAYLAND_DISPLAY").is_none_or(|v| v.is_empty()) }

/// The keys that are set, as the agent understands "auto".
fn keys_of(shortcut: &str) -> &str { if shortcut != "auto" { shortcut } else if is_x11() { KEYS[0] } else { "" } }

struct Row { clip: Value, row: gtk::ListBoxRow, note: gtk::Label }

pub struct Recent {
    pub root: gtk::Box, search: gtk::SearchEntry, list: gtk::ListBox, scroll: gtk::ScrolledWindow, empty: gtk::Label, footer: gtk::Box, hint: gtk::Label, undo: gtk::Button, clear: gtk::Button, preview: adw::Bin,
    /// The panel: always one clip selected, and a choice ends it.
    panel: bool, done: Box<dyn Fn(Done)>,
    rows: RefCell<Vec<Row>>, state: RefCell<Value>, revealed: RefCell<HashSet<String>>, pictures: RefCell<HashMap<String, gdk::Texture>>, /** Answers to older questions are late. */ asked: Cell<u64>,
}

pub enum Done { /** Take it, and press the keys for paste or not. */ Pick { id: String, paste: bool }, Failed(String) }

fn id_of(v: &Value) -> String { text(v, "id").to_owned() }

/// "From Pixel · 5 min ago"
fn note(c: &Value) -> String {
    let when = when(c["at"].as_i64().unwrap_or(0));
    match (text(c, "peer"), c["sent"] == true) { ("", _) => when, (p, true) => format!("{} {p} · {when}", t("To", "На")), (p, false) => format!("{} {p} · {when}", t("From", "С")) }
}

fn when(at: i64) -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64);
    match ((now - at).max(0) / 60_000, russian()) {
        (0, r) => if r { "только что" } else { "just now" }.into(),
        (m @ 1..60, r) => if r { format!("{m} мин назад") } else { format!("{m} min ago") },
        (m @ 60..1440, r) => if r { format!("{} ч назад", m / 60) } else { format!("{} h ago", m / 60) },
        (m, r) => if r { format!("{} дн. назад", m / 1440) } else { format!("{} days ago", m / 1440) },
    }
}

fn icon_button(icon: &str, label: &str) -> gtk::Button {
    let b = gtk::Button::builder().icon_name(icon).tooltip_text(label).valign(gtk::Align::Center).css_classes(["flat"]).focus_on_click(false).build();
    b.update_property(&[gtk::accessible::Property::Label(label)]);
    b
}

/// A picture made smaller, off the main thread. The thread gives back bytes: a picture itself can't leave it.
async fn picture(file: String, most: i32, square: bool) -> Option<(gdk::Texture, i32, i32)> {
    let (bytes, w, h, stride, alpha, full) = gio::spawn_blocking(move || {
        let (_, w, h) = gdk_pixbuf::Pixbuf::file_info(&file)?;
        let p = if w.max(h) > most { gdk_pixbuf::Pixbuf::from_file_at_scale(&file, most, most, true) } else { gdk_pixbuf::Pixbuf::from_file(&file) }.ok()?;
        let p = p.apply_embedded_orientation().unwrap_or(p);
        // The middle of it, for a small one in a list.
        let side = p.width().min(p.height());
        let p = if square { p.new_subpixbuf((p.width() - side) / 2, (p.height() - side) / 2, side, side) } else { p };
        Some((p.read_pixel_bytes(), p.width(), p.height(), p.rowstride() as usize, p.has_alpha(), (w, h)))
    }).await.ok()??;
    let format = if alpha { gdk::MemoryFormat::R8g8b8a8 } else { gdk::MemoryFormat::R8g8b8 };
    Some((gdk::MemoryTexture::new(w, h, format, &bytes, stride).upcast(), full.0, full.1))
}

/// The beginning of a text, and whether that is all of it.
fn beginning(file: &str) -> Option<(String, bool)> {
    use std::io::Read;
    let mut bytes = vec![];
    std::fs::File::open(file).ok()?.take(SHOWN as u64 * 4 + 1).read_to_end(&mut bytes).ok()?;
    let whole = bytes.len() <= SHOWN * 4;
    let text = match std::str::from_utf8(&bytes) { Ok(t) => t, Err(e) => std::str::from_utf8(&bytes[..e.valid_up_to()]).unwrap_or("") };
    let shown: String = text.chars().take(SHOWN).collect();
    let all = whole && shown.len() == text.len();
    // GTK ends a text at the first zero.
    Some((shown.replace('\0', "\u{fffd}"), all))
}

impl Recent {
    pub fn new(panel: bool, done: impl Fn(Done) + 'static) -> Rc<Recent> {
        let search = gtk::SearchEntry::builder().placeholder_text(t("Search clips", "Поиск в недавних")).hexpand(true).search_delay(120).build();
        let list = gtk::ListBox::builder().selection_mode(if panel { gtk::SelectionMode::Browse } else { gtk::SelectionMode::None }).css_classes(if panel { vec!["navigation-sidebar", "clips"] } else { vec!["boxed-list", "clips"] }).build();
        list.update_property(&[gtk::accessible::Property::Label(t("Recent", "Недавние"))]);
        let empty = gtk::Label::builder().wrap(true).justify(gtk::Justification::Center).css_classes(["dim-label"]).margin_top(36).margin_bottom(36).margin_start(24).margin_end(24).build();
        let inner = gtk::Box::new(gtk::Orientation::Vertical, 0);
        inner.append(&empty);
        inner.append(&list);
        let scroll = gtk::ScrolledWindow::builder().hscrollbar_policy(gtk::PolicyType::Never).vexpand(true).build();
        let (undo, clear) = (gtk::Button::builder().label(t("Undo", "Вернуть")).build(), gtk::Button::builder().label(t("Clear", "Очистить")).tooltip_text(t("Everything except pinned clips", "Всё, кроме закреплённых")).build());
        let hint = gtk::Label::builder().wrap(true).xalign(0.0).hexpand(true).css_classes(["caption", "dim-label"]).build();
        let footer = gtk::Box::builder().spacing(8).margin_top(8).margin_bottom(8).margin_start(12).margin_end(12).visible(false).build();
        let preview = adw::Bin::new();
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let bar = gtk::Box::builder().spacing(8).margin_top(12).margin_bottom(8).margin_start(12).margin_end(12).build();
        bar.append(&search);
        if panel {
            scroll.set_child(Some(&inner));
            let open = gtk::ToggleButton::builder().icon_name("sidebar-show-right-symbolic").tooltip_text(t("Preview (Ctrl+Y)", "Просмотр (Ctrl+Y)")).css_classes(["flat"]).focus_on_click(false).action_name("panel.preview").build();
            open.update_property(&[gtk::accessible::Property::Label(t("Preview", "Просмотр"))]);
            bar.append(&open);
            footer.append(&hint);
        } else {
            let clamp = adw::Clamp::builder().maximum_size(600).child(&inner).margin_start(12).margin_end(12).margin_bottom(24).build();
            scroll.set_child(Some(&clamp));
            bar.append(&clear);
            footer.append(&hint);
        }
        footer.append(&undo);
        root.append(&bar);
        root.append(&scroll);
        root.append(&footer);
        let me = Rc::new(Recent { root, search, list, scroll, empty, footer, hint, undo, clear, preview, panel, done: Box::new(done), rows: RefCell::default(), state: RefCell::new(Value::Null), revealed: RefCell::default(), pictures: RefCell::default(), asked: Cell::new(0) });
        me.search.connect_search_changed(glib::clone!(#[weak] me, move |_| me.refresh(true)));
        me.undo.connect_clicked(glib::clone!(#[weak] me, move |_| me.tell(json!({"do": "undo"}))));
        me.clear.connect_clicked(glib::clone!(#[weak] me, move |_| me.tell(json!({"do": "forget"}))));
        me.list.connect_row_activated(glib::clone!(#[weak] me, move |_, r| me.pick(r.index(), me.panel)));
        me.list.connect_row_selected(glib::clone!(#[weak] me, move |_, _| if me.preview.is_mapped() { me.show_preview() }));
        me.preview.connect_map(glib::clone!(#[weak] me, move |_| me.show_preview()));
        // "5 min ago" grows old.
        glib::timeout_add_seconds_local(30, glib::clone!(#[weak] me, #[upgrade_or] glib::ControlFlow::Break, move || { for r in me.rows.borrow().iter() { r.note.set_label(&note(&r.clip)) } glib::ControlFlow::Continue }));
        me
    }

    fn tell(self: &Rc<Self>, request: Value) {
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            let a = service::ask(request).await;
            if text(&a, "is") == "error" { (me.done)(Done::Failed(known::say(text(&a, "message"), russian()))) }
            me.refresh(false);
        }));
    }

    /// Asks the service anew. `searched`: for other words, so the selection starts at the top.
    pub fn refresh(self: &Rc<Self>, searched: bool) {
        self.asked.set(self.asked.get() + 1);
        let mine = self.asked.get();
        glib::spawn_future_local(glib::clone!(#[strong(rename_to = me)] self, async move {
            let a = service::ask(json!({"do": "recent", "search": me.search.text().as_str()})).await;
            if me.asked.get() == mine { me.show(a, searched) }
        }));
    }

    fn show(self: &Rc<Self>, a: Value, searched: bool) {
        let none = vec![];
        let clips = a["clips"].as_array().unwrap_or(&none);
        let selected = self.list.selected_row().map(|r| r.index().max(0) as usize);
        let same = { let rows = self.rows.borrow(); rows.len() == clips.len() && rows.iter().zip(clips).all(|(r, c)| r.clip == *c) && self.state.borrow()["hides"] == a["hides"] };
        if !same {
            let id = selected.and_then(|i| self.rows.borrow().get(i).map(|r| id_of(&r.clip)));
            let focused = self.list.focus_child().and_downcast::<gtk::ListBoxRow>().map(|r| r.index());
            self.list.remove_all();
            let rows: Vec<Row> = clips.iter().enumerate().map(|(i, c)| self.row(i, c, a["hides"] == true)).collect();
            for r in &rows { self.list.append(&r.row) }
            // The same clip stays selected; if it's gone, the one in its place.
            let at = if searched { 0 } else { id.and_then(|id| clips.iter().position(|c| text(c, "id") == id)).or(selected).unwrap_or(0) }.min(rows.len().saturating_sub(1));
            if let (true, Some(r)) = (self.panel, rows.get(at)) { self.list.select_row(Some(&r.row)); }
            if let (false, Some(r)) = (self.panel, focused.and_then(|i| rows.get((i.max(0) as usize).min(rows.len().saturating_sub(1))))) { r.row.grab_focus(); }
            *self.rows.borrow_mut() = rows;
            if self.panel { self.reveal_selected() }
            if self.preview.is_mapped() { self.show_preview() }
        }
        self.list.set_visible(!clips.is_empty());
        self.empty.set_visible(clips.is_empty());
        let off = a["limit"] == 0;
        let gap = if text(&a, "is") != "recent" { Some(known::say(text(&a, "message"), russian())) }
            else if off { Some(t("Recent is off. Copies still go to your devices; they just aren’t kept here.", "Недавние выключены. Копии по-прежнему уходят на ваши устройства, просто здесь не хранятся.").to_owned()) }
            else if a["alone"] == true { Some(t("No device is paired, so new copies don’t show up here.", "Нет сопряжённых устройств, поэтому новые копии сюда не попадают.").into()) }
            else if a["paused"] == true { Some(t("Syncing is paused, so new copies don’t show up here.", "Синхронизация приостановлена, поэтому новые копии сюда не попадают.").into()) } else { None };
        self.empty.set_label(&if !self.search.text().trim().is_empty() { t("Nothing found", "Ничего не найдено").to_owned() } else { gap.clone().unwrap_or_else(|| t("Copy something on any of your devices and it shows up here.", "Скопируйте что-нибудь на любом из устройств, и оно появится здесь.").into()) });
        self.hint.set_label(if clips.is_empty() { "" } else { gap.as_deref().unwrap_or("") });
        let undo = a["removed"].as_u64().unwrap_or(0) > 0;
        self.undo.set_visible(undo);
        self.footer.set_visible(undo || !self.hint.label().is_empty());
        self.clear.set_sensitive(clips.iter().any(|c| c["pinned"] != true));
        *self.state.borrow_mut() = a;
    }

    fn row(self: &Rc<Self>, i: usize, c: &Value, hides: bool) -> Row {
        let (id, kind, secret) = (id_of(c), text(c, "kind"), c["secret"] == true && hides);
        let hidden = secret && !self.revealed.borrow().contains(&id);
        let title = if hidden { t("Password or code", "Пароль или код").to_owned() }
            else if secret { beginning(text(c, "file")).map(|(s, _)| s.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(400).collect()).unwrap_or_default() }
            else if let Some(x) = c["excerpt"].as_str() { x.to_owned() }
            else if kind == "image" { format!("{} · {}", t("Image", "Картинка"), glib::format_size(c["size"].as_u64().unwrap_or(0))) }
            else if text(c, "preview").is_empty() { t("Blank text", "Пустой текст").into() }
            else { text(c, "preview").trim_start_matches("https://").to_owned() };
        let b = gtk::Box::builder().spacing(12).margin_top(6).margin_bottom(6).margin_start(if self.panel { 4 } else { 12 }).margin_end(6).build();
        let shape = gtk::Overlay::builder().width_request(36).height_request(36).valign(gtk::Align::Center).build();
        let icon = gtk::Image::from_icon_name(if hidden || c["secret"] == true && kind != "image" { "dialog-password-symbolic" } else { match kind { "image" => "image-x-generic-symbolic", "url" => "web-browser-symbolic", _ => "text-x-generic-symbolic" } });
        icon.add_css_class("dim-label");
        shape.set_child(Some(&icon));
        if kind == "image" && !hidden { self.thumbnail(&shape, &id, text(c, "file")) }
        b.append(&shape);
        let words = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(2).hexpand(true).valign(gtk::Align::Center).build();
        // GTK ends a text at the first zero.
        words.append(&gtk::Label::builder().label(title.replace('\0', "\u{fffd}")).xalign(0.0).ellipsize(pango::EllipsizeMode::End).single_line_mode(true).build());
        let below = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        if c["pinned"] == true { let p = gtk::Image::from_icon_name("view-pin-symbolic"); p.set_pixel_size(12); p.update_property(&[gtk::accessible::Property::Label(t("Pinned", "Закреплено"))]); below.append(&p) }
        let note = gtk::Label::builder().label(note(c)).xalign(0.0).ellipsize(pango::EllipsizeMode::End).css_classes(["caption", "dim-label"]).build();
        below.append(&note);
        words.append(&below);
        b.append(&words);
        let actions = gtk::Box::builder().valign(gtk::Align::Center).css_classes(["clip-actions"]).build();
        let act = |icon: &str, label: &str, f: Box<dyn Fn(&Rc<Self>)>| { let b = icon_button(icon, label); b.connect_clicked(glib::clone!(#[weak(rename_to = me)] self, move |_| f(&me))); actions.append(&b) };
        if secret {
            let id = id.clone();
            act(if hidden { "view-reveal-symbolic" } else { "view-conceal-symbolic" }, if hidden { t("Show", "Показать") } else { t("Hide", "Скрыть") }, Box::new(move |me| { { let mut r = me.revealed.borrow_mut(); if !r.remove(&id) { r.insert(id.clone()); } } me.redraw() }));
        }
        if !hidden && (kind == "url" || kind == "image") {
            let (file, link) = (text(c, "file").to_owned(), kind == "url");
            act("adw-external-link-symbolic", t("Open", "Открыть"), Box::new(move |me| me.open(&file, link)));
        }
        let (pinned, one, other) = (c["pinned"] == true, id.clone(), id);
        act(if pinned { "view-pin-symbolic" } else { "view-pin-symbolic" }, if pinned { t("Unpin", "Открепить") } else { t("Pin", "Закрепить") }, Box::new(move |me| me.tell(json!({"do": "pin", "id": one, "on": !pinned}))));
        act("user-trash-symbolic", t("Delete", "Удалить"), Box::new(move |me| me.tell(json!({"do": "forget", "ids": [other]}))));
        b.append(&actions);
        if self.panel && i < 9 { b.append(&gtk::Label::builder().label(format!("{}", i + 1)).css_classes(["caption", "dim-label", "numeric"]).width_chars(2).build()) }
        let row = gtk::ListBoxRow::builder().child(&b).activatable(true).build();
        row.update_property(&[gtk::accessible::Property::Label(&format!("{title}, {}", note.label()))]);
        Row { clip: c.clone(), row, note }
    }

    /// The rows anew, without asking.
    fn redraw(self: &Rc<Self>) { let a = self.state.replace(Value::Null); self.show(a, false) }

    fn thumbnail(self: &Rc<Self>, place: &gtk::Overlay, id: &str, file: &str) {
        let show = |place: &gtk::Overlay, p: &gdk::Texture| place.set_child(Some(&gtk::Image::builder().paintable(p).pixel_size(36).overflow(gtk::Overflow::Hidden).css_classes(["thumbnail"]).build()));
        if let Some(p) = self.pictures.borrow().get(id) { return show(place, p) }
        let (id, file) = (id.to_owned(), file.to_owned());
        glib::spawn_future_local(glib::clone!(#[weak(rename_to = me)] self, #[weak] place, async move { if let Some((p, _, _)) = picture(file, 144, true).await { show(&place, &p); me.pictures.borrow_mut().insert(id, p); } }));
    }

    fn open(self: &Rc<Self>, file: &str, link: bool) {
        let parent = self.root.root().and_downcast::<gtk::Window>();
        if link {
            // It is one web link by the rules of the protocol, never something that starts a program.
            if let Some((l, true)) = beginning(file) { if l.trim().starts_with("http") { gtk::UriLauncher::new(l.trim()).launch(parent.as_ref(), gio::Cancellable::NONE, |_| {}) } }
        } else {
            // The name of the file says nothing about what is in it, so the viewer gets a copy that does.
            let to = glib::user_runtime_dir().join("syncliko-picture");
            let named = to.join(if std::fs::read(file).is_ok_and(|b| b.starts_with(b"\xff\xd8")) { "Syncliko.jpg" } else { "Syncliko.png" });
            let _ = std::fs::create_dir_all(&to);
            let _ = std::fs::set_permissions(&to, std::os::unix::fs::PermissionsExt::from_mode(0o700));
            if std::fs::copy(file, &named).is_ok() { gtk::FileLauncher::new(Some(&gio::File::for_path(named))).launch(parent.as_ref(), gio::Cancellable::NONE, |_| {}) }
        }
    }

    // ---- the panel

    fn selected(&self) -> usize { self.list.selected_row().map_or(0, |r| r.index().max(0) as usize) }
    fn select(&self, i: usize) { if let Some(r) = self.rows.borrow().get(i) { self.list.select_row(Some(&r.row)) } self.reveal_selected() }

    pub fn step(&self, by: isize, around: bool) {
        let n = self.rows.borrow().len();
        if n == 0 { return }
        let to = self.selected() as isize + by;
        self.select(if around { to.rem_euclid(n as isize) } else { to.clamp(0, n as isize - 1) } as usize)
    }

    /// Scrolls only as far as it has to.
    fn reveal_selected(&self) {
        let (scroll, list) = (self.scroll.clone(), self.list.clone());
        glib::idle_add_local_once(move || {
            let (Some(row), adj) = (list.selected_row(), scroll.vadjustment()) else { return };
            let Some(b) = row.compute_bounds(&list) else { return };
            let (top, bottom) = (b.y() as f64, (b.y() + b.height()) as f64);
            if top < adj.value() { adj.set_value(top) } else if bottom > adj.value() + adj.page_size() { adj.set_value(bottom - adj.page_size()) }
        });
    }

    pub fn pick(&self, i: i32, paste: bool) { if let Some(r) = self.rows.borrow().get(i.max(0) as usize) { (self.done)(Done::Pick { id: id_of(&r.clip), paste }) } }
    pub fn pick_selected(&self, paste: bool) { self.pick(self.selected() as i32, paste) }
    pub fn pin_selected(self: &Rc<Self>) { let c = self.rows.borrow().get(self.selected()).map(|r| r.clip.clone()); if let Some(c) = c { self.tell(json!({"do": "pin", "id": c["id"], "on": c["pinned"] != true})) } }
    pub fn delete_selected(self: &Rc<Self>) { let c = self.rows.borrow().get(self.selected()).map(|r| r.clip.clone()); if let Some(c) = c { self.tell(json!({"do": "forget", "ids": [c["id"]]})) } }
    fn can_undo(&self) -> bool { self.state.borrow()["removed"].as_u64().unwrap_or(0) > 0 }
    pub fn undo(self: &Rc<Self>) { if self.can_undo() { self.tell(json!({"do": "undo"})) } }
    /// False if there was nothing to clear.
    pub fn clear_search(&self) -> bool { let had = !self.search.text().is_empty(); self.search.set_text(""); had }
    pub fn focus_search(&self) { self.search.grab_focus(); }
    pub fn preview(&self) -> &adw::Bin { &self.preview }

    fn show_preview(self: &Rc<Self>) {
        let Some(c) = self.rows.borrow().get(self.selected()).map(|r| r.clip.clone()) else { return self.preview.set_child(gtk::Widget::NONE) };
        let id = id_of(&c);
        let hidden = c["secret"] == true && self.state.borrow()["hides"] != false && !self.revealed.borrow().contains(&id);
        let all = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let at = glib::DateTime::from_unix_local(c["at"].as_i64().unwrap_or(0) / 1000).and_then(|d| d.format("%x %H:%M")).map(|s| s.to_string()).unwrap_or_default();
        let from = match (text(&c, "peer"), c["sent"] == true) { ("", _) => at, (p, true) => format!("{} {p} · {at}", t("To", "На")), (p, false) => format!("{} {p} · {at}", t("From", "С")) };
        let about = gtk::Label::builder().label(&from).wrap(true).xalign(0.0).css_classes(["caption", "dim-label"]).margin_top(8).margin_bottom(8).margin_start(12).margin_end(12).build();
        let size = glib::format_size(c["size"].as_u64().unwrap_or(0));
        if hidden {
            let b = gtk::Button::builder().label(t("Show", "Показать")).halign(gtk::Align::Center).focus_on_click(false).build();
            b.connect_clicked(glib::clone!(#[weak(rename_to = me)] self, move |_| { me.revealed.borrow_mut().insert(id.clone()); me.redraw(); me.show_preview() }));
            all.append(&adw::StatusPage::builder().icon_name("dialog-password-symbolic").title(t("Password or code", "Пароль или код")).child(&b).vexpand(true).css_classes(["compact"]).build());
        } else if text(&c, "kind") == "image" {
            let place = gtk::Picture::builder().content_fit(gtk::ContentFit::ScaleDown).vexpand(true).margin_top(12).margin_start(12).margin_end(12).build();
            all.append(&place);
            let file = text(&c, "file").to_owned();
            glib::spawn_future_local(glib::clone!(#[weak] place, #[weak] about, async move { if let Some((p, w, h)) = picture(file, 720, false).await { place.set_paintable(Some(&p)); about.set_label(&format!("{from}\n{w} × {h} · {size}")) } }));
        } else {
            let (shown, is_all) = beginning(text(&c, "file")).unwrap_or_default();
            about.set_label(&if is_all { format!("{from}\n{}: {}", t("Characters", "Знаков"), shown.chars().count()) } else { format!("{from}\n{size}. {}", t("Only the beginning is shown", "Показано только начало")) });
            let l = gtk::Label::builder().label(shown).wrap(true).wrap_mode(pango::WrapMode::WordChar).xalign(0.0).yalign(0.0).margin_top(12).margin_bottom(12).margin_start(12).margin_end(12).build();
            all.append(&gtk::ScrolledWindow::builder().hscrollbar_policy(gtk::PolicyType::Never).vexpand(true).child(&l).build());
        }
        all.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        all.append(&about);
        self.preview.set_child(Some(&all));
    }
}

// ---- quick paste

/// Pressed again while its keys are held it goes down the list, and letting go picks, like Alt+Tab.
#[derive(Clone, Copy, PartialEq)]
enum Hold { None, /** Just opened: whether the keys are down isn't known at once. */ New, Opened, Cycling }

pub struct Panel { pub window: adw::ApplicationWindow, view: Rc<Recent>, hold: Rc<Cell<Hold>> }

const HELD: gdk::ModifierType = gdk::ModifierType::CONTROL_MASK.union(gdk::ModifierType::ALT_MASK).union(gdk::ModifierType::SUPER_MASK);

/// Asks the X server together with the place of the pointer: what GDK remembers of the keyboard comes from events, and of those we had none yet.
fn held(w: &adw::ApplicationWindow) -> bool {
    let Some(seat) = WidgetExt::display(w).default_seat() else { return false };
    if seat.keyboard().is_some_and(|k| k.modifier_state().intersects(HELD)) { return !is_x11() || pointer_says(w, &seat) }
    is_x11() && pointer_says(w, &seat)
}
fn pointer_says(w: &adw::ApplicationWindow, seat: &gdk::Seat) -> bool { w.surface().zip(seat.pointer()).and_then(|(s, p)| s.device_position(&p)).is_some_and(|(_, _, m)| m.intersects(HELD)) }

impl Panel {
    pub fn open(app: &adw::Application) -> Rc<Panel> {
        let window = adw::ApplicationWindow::builder().application(app).title(t("Syncliko: Recent", "Syncliko: недавние")).default_width(560).default_height(430).resizable(false).build();
        window.add_css_class("quick-paste");
        let view = Recent::new(true, glib::clone!(#[weak] window, #[weak] app, move |d| match d {
            Done::Pick { id, paste } => {
                // The program below gets the keyboard back before the service answers. The app lives on until that.
                let stay = app.hold();
                window.close();
                glib::spawn_future_local(async move { let _stay = stay; service::ask(json!({"do": "pick", "id": id, "paste": paste})).await; });
            }
            Done::Failed(_) => {}
        }));
        let side = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        view.root.set_size_request(560, -1);
        view.root.set_hexpand(true);
        side.append(&view.root);
        let more = gtk::Box::builder().visible(false).build();
        more.append(&gtk::Separator::new(gtk::Orientation::Vertical));
        view.preview().set_size_request(360, -1);
        more.append(view.preview());
        side.append(&more);
        let handle = gtk::WindowHandle::builder().child(&side).build();
        window.set_content(Some(&handle));

        let hold = Rc::new(Cell::new(Hold::New));
        let memory = glib::user_data_dir().join("syncliko/preview");
        let group = gio::SimpleActionGroup::new();
        let show = gio::SimpleAction::new_stateful("preview", None, &memory.exists().to_variant());
        more.set_visible(memory.exists());
        show.connect_activate(glib::clone!(#[weak] more, #[weak] window, move |a, _| {
            let on = !more.is_visible();
            a.set_state(&on.to_variant());
            more.set_visible(on);
            window.set_default_size(if on { 920 } else { 560 }, 430);
            // Only that it is there counts.
            if on { let _ = std::fs::create_dir_all(glib::user_data_dir().join("syncliko")); let _ = std::fs::write(&memory, ""); } else { let _ = std::fs::remove_file(&memory); }
        }));
        group.add_action(&show);
        window.insert_action_group("panel", Some(&group));

        let keys = gtk::EventControllerKey::new();
        // Before the search field gets them.
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        keys.connect_key_pressed(glib::clone!(#[weak] view, #[weak] window, #[strong] hold, #[strong] show, #[upgrade_or] glib::Propagation::Proceed, move |_, key, _, m| {
            use gdk::Key;
            let (ctrl, alt) = (m.contains(gdk::ModifierType::CONTROL_MASK), m.contains(gdk::ModifierType::ALT_MASK));
            match key {
                // Also while the keys of the shortcut are still down: then letting go doesn't paste any more.
                Key::Escape => if hold.get() != Hold::None || !view.clear_search() { hold.set(Hold::None); window.close() },
                Key::Down | Key::KP_Down => view.step(1, false),
                Key::Up | Key::KP_Up => view.step(-1, false),
                Key::Return | Key::KP_Enter => if hold.get() != Hold::None && held(&window) { hold.set(Hold::Cycling) } else { view.pick_selected(!alt) },
                Key::v | Key::V | Key::Cyrillic_em | Key::Cyrillic_EM if ctrl && alt && hold.get() != Hold::None => { hold.set(Hold::Cycling); view.step(1, true) }
                Key::Delete if ctrl => view.delete_selected(),
                Key::BackSpace if ctrl && view.search.text().is_empty() => view.delete_selected(),
                Key::p | Key::P | Key::Cyrillic_ze | Key::Cyrillic_ZE if ctrl => view.pin_selected(),
                Key::z | Key::Z | Key::Cyrillic_ya | Key::Cyrillic_YA if ctrl && view.can_undo() => view.undo(),
                Key::y | Key::Y | Key::Cyrillic_en | Key::Cyrillic_EN if ctrl => show.activate(None),
                _ if ctrl && !alt => match key.to_unicode().and_then(|c| c.to_digit(10)).filter(|d| *d > 0) { Some(d) => view.pick(d as i32 - 1, true), None => return glib::Propagation::Proceed },
                _ => return glib::Propagation::Proceed,
            }
            glib::Propagation::Stop
        }));
        window.add_controller(keys);

        // Looked up rather than told by events: the window may not have the keyboard yet, and a quick hand is faster.
        let since = std::time::Instant::now();
        glib::timeout_add_local(std::time::Duration::from_millis(25), glib::clone!(#[weak] window, #[weak] view, #[strong] hold, #[upgrade_or] glib::ControlFlow::Break, move || {
            match hold.get() {
                Hold::New if held(&window) => hold.set(Hold::Opened),
                Hold::New if since.elapsed().as_millis() > 400 => hold.set(Hold::None),
                Hold::Opened if !held(&window) => hold.set(Hold::None),
                Hold::Cycling if !held(&window) => { hold.set(Hold::None); view.pick_selected(true); return glib::ControlFlow::Break }
                _ => {}
            }
            glib::ControlFlow::Continue
        }));

        // A click outside, or another program came to the front.
        let was = Cell::new(false);
        window.connect_is_active_notify(glib::clone!(#[strong] hold, move |w| if w.is_active() { was.set(true) } else if was.get() {
            // On X11 the keys of the shortcut take the keyboard away for as long as they are down.
            glib::timeout_add_local_once(std::time::Duration::from_millis(120), glib::clone!(#[weak] w, #[strong] hold, move || if !w.is_active() && hold.get() == Hold::None { w.close() }));
        }));
        view.refresh(true);
        window.present();
        view.focus_search();
        // Whatever is copied or removed meanwhile.
        glib::spawn_future_local(glib::clone!(#[weak] view, async move {
            let (_open, events) = service::talk(json!({"do": "watch"}));
            while let Ok(e) = events.recv().await { if !view.root.is_mapped() { return } if text(&e, "is") == "recentChanged" { view.refresh(false) } }
        }));
        Rc::new(Panel { window, view, hold })
    }

    /// The shortcut once more: down the list while its keys are held, else it closes.
    pub fn again(&self) { if self.hold.get() != Hold::None && held(&self.window) { self.hold.set(Hold::Cycling); self.view.step(1, true) } else { self.window.close() } }
}

// ---- settings

pub fn settings(parent: &adw::ApplicationWindow) {
    let page = adw::PreferencesPage::new();
    let dialog = adw::PreferencesDialog::builder().title(t("Settings", "Настройки")).content_height(560).build();
    let recent = adw::PreferencesGroup::builder().title(t("Recent", "Недавние")).description(t("What you copy here and what comes from your devices is kept on this computer, passwords included. Only you can read it.", "Скопированное здесь и пришедшее с ваших устройств хранится на этом компьютере, включая пароли. Прочитать это можете только вы.")).build();
    let limit = adw::ComboRow::builder().title(t("Keep in Recent", "Хранить в недавних")).model(&gtk::StringList::new(&[t("Nothing", "Ничего"), t("30 clips", "30 копий"), t("100 clips", "100 копий")])).build();
    let hides = adw::SwitchRow::builder().title(t("Hide Passwords", "Скрывать пароли")).subtitle(t("What a password manager marks as secret shows as “Password or code” until you reveal it.", "То, что менеджер паролей пометил как секрет, выглядит как «Пароль или код», пока вы его не откроете.")).build();
    let names: Vec<&str> = KEYS.iter().map(|k| if k.is_empty() { t("Off", "Выключено") } else { k }).collect();
    let keys = adw::ComboRow::builder().title(t("Shortcut", "Сочетание")).model(&gtk::StringList::new(&names)).build();
    recent.add(&limit);
    recent.add(&hides);
    page.add(&recent);
    let quick = adw::PreferencesGroup::builder().title(t("Quick Paste", "Быстрая вставка")).build();
    quick.add(&keys);
    page.add(&quick);
    dialog.add(&page);
    dialog.present(Some(parent));
    glib::spawn_future_local(async move {
        let a = service::ask(json!({"do": "recent"})).await;
        limit.set_selected(match a["limit"].as_u64() { Some(0) => 0, Some(100) => 2, _ => 1 });
        hides.set_active(a["hides"] != false);
        let now = keys_of(text(&a, "shortcut")).to_owned();
        keys.set_selected(KEYS.iter().position(|k| *k == now).unwrap_or(0) as u32);
        let explain = move |quick: &adw::PreferencesGroup, refused: bool| quick.set_description(Some(if refused { t("The desktop doesn’t give Syncliko these keys. Choose others, or bind the command “syncliko-window --recent” in the settings of the desktop.", "Система не отдаёт Syncliko это сочетание. Выберите другое или назначьте в настройках системы команду «syncliko-window --recent».") }
            else if is_x11() { t("Press the keys in any program, pick a clip, and it’s pasted there.", "Нажмите сочетание в любой программе, выберите копию, и она вставится туда.") }
            else { t("Press the keys in any program, pick a clip, then press Ctrl+V. The desktop asks once whether Syncliko may have them.", "Нажмите сочетание в любой программе, выберите копию, затем Ctrl+V. Система один раз спросит, можно ли отдать его Syncliko.") }));
        explain(&quick, a["refused"] == true && !now.is_empty());
        let tell = |v: Value| { glib::spawn_future_local(async move { service::ask(v).await; }); };
        limit.connect_selected_notify(move |l| { let most = [0, 30, 100][l.selected().min(2) as usize]; tell(json!({"do": "keep", "limit": most})) });
        hides.connect_active_notify(move |h| tell(json!({"do": "keep", "hides": h.is_active()})));
        keys.connect_selected_notify(move |k| {
            let chosen = KEYS[k.selected().min(3) as usize];
            tell(json!({"do": "keep", "shortcut": chosen}));
            glib::spawn_future_local(glib::clone!(#[weak] quick, async move { glib::timeout_future_seconds(1).await; let a = service::ask(json!({"do": "recent"})).await; explain(&quick, a["refused"] == true && !text(&a, "shortcut").is_empty()) }));
        });
    });
}

pub const STYLE: &str = "
.clips .clip-actions { opacity: 0; }
.clips row:hover .clip-actions, .clips row:selected .clip-actions, .clips row:focus-within .clip-actions { opacity: 1; }
.thumbnail { border-radius: 6px; }
window.quick-paste { border-radius: 14px; }
";

