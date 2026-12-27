//! "Add a device": show a code, paste an invite, or pick a computer nearby. Then compare the digits.

use crate::{known, service, verify};
use crate::text;
use crate::words::{devices, t};
use adw::prelude::*;
use gtk::{gdk, glib};
use serde_json::{Value, json};

pub fn open(parent: &adw::ApplicationWindow) {
    let nav = adw::NavigationView::new();
    let dialog = adw::Dialog::builder().title(t("Add a Device", "Добавить устройство")).content_width(400).content_height(560).child(&nav).build();
    let page = adw::PreferencesPage::new();
    let g = adw::PreferencesGroup::new();
    let way = |title: &str, sub: &str, icon: &str| { let r = adw::ActionRow::builder().title(title).subtitle(sub).activatable(true).build(); r.add_prefix(&gtk::Image::from_icon_name(icon)); r.add_suffix(&gtk::Image::from_icon_name("go-next-symbolic")); g.add(&r); r };
    let show = way(t("A phone, or by invite", "Телефон или по приглашению"), t("Shows a code to scan or to copy", "Покажет код, который можно отсканировать или скопировать"), "phone-symbolic");
    let near = way(t("A computer nearby", "Компьютер рядом"), t("Both in the same local network", "Оба в одной локальной сети"), "computer-symbolic");
    let paste = way(t("I have an invite", "У меня есть приглашение"), t("From the other device, for example a server", "С другого устройства, например с сервера"), "edit-paste-symbolic");
    page.add(&g);
    nav.add(&wrap(t("Add a Device", "Добавить устройство"), &page));
    let start = |request: fn() -> Value| glib::clone!(#[weak] nav, #[weak] dialog, move |_: &adw::ActionRow| follow(&nav, &dialog, request()));
    show.connect_activated(start(|| json!({"do": "pair"})));
    near.connect_activated(glib::clone!(#[weak] nav, #[weak] dialog, move |_| nearby(&nav, &dialog)));
    paste.connect_activated(glib::clone!(#[weak] nav, #[weak] dialog, move |_| invited(&nav, &dialog)));
    dialog.present(Some(parent));
    #[cfg(debug_assertions)]
    preview(&nav, &dialog);
}

/// For screenshots: SYNCLIKO_SHOW opens a page by itself.
#[cfg(debug_assertions)]
fn preview(nav: &adw::NavigationView, dialog: &adw::Dialog) {
    match std::env::var("SYNCLIKO_SHOW").as_deref() {
        Ok("code") => follow(nav, dialog, json!({"do": "pair"})),
        Ok("nearby") => nearby(nav, dialog),
        Ok("compare") => {
            let (to, _) = async_channel::unbounded();
            let bin = adw::Bin::new();
            bin.set_child(Some(&compare(&json!({"digits": "482 913", "name": "Pixel 11", "devices": 3, "adds": true, "limited": false}), &to, &bin)));
            nav.push(&wrap(t("Add a Device", "Добавить устройство"), &bin));
        }
        _ => {}
    }
}

fn wrap(title: &str, child: &impl IsA<gtk::Widget>) -> adw::NavigationPage {
    let v = adw::ToolbarView::new();
    v.add_top_bar(&adw::HeaderBar::new());
    v.set_content(Some(child));
    adw::NavigationPage::new(&v, title)
}

fn message(icon: &str, title: &str, body: &str, child: Option<&gtk::Widget>) -> adw::StatusPage {
    let p = adw::StatusPage::builder().icon_name(icon).title(title).description(glib::markup_escape_text(body)).build();
    p.set_child(child);
    p
}

fn invited(nav: &adw::NavigationView, dialog: &adw::Dialog) {
    let entry = adw::EntryRow::builder().title(t("Invite", "Приглашение")).show_apply_button(true).build();
    let g = adw::PreferencesGroup::builder().description(t("Paste the text that the other device shows. Use only invites you have just made yourself.", "Вставьте текст, который показывает другое устройство. Пользуйтесь только приглашением, которое сами только что создали.")).build();
    g.add(&entry);
    let page = adw::PreferencesPage::new();
    page.add(&g);
    entry.connect_apply(glib::clone!(#[weak] nav, #[weak] dialog, move |e| follow(&nav, &dialog, json!({"do": "join", "invite": e.text().trim()}))));
    nav.push(&wrap(t("Invite", "Приглашение"), &page));
}

fn nearby(nav: &adw::NavigationView, dialog: &adw::Dialog) {
    let page = adw::PreferencesPage::new();
    let own = adw::PreferencesGroup::builder().description(t("Open “Add a device” on the other computer too. One of them waits, the other picks it from the list.", "Откройте «Добавить устройство» и на другом компьютере. Один ждёт, другой выбирает его из списка.")).build();
    let wait = adw::ActionRow::builder().title(t("Let others find this computer", "Дать найти этот компьютер")).activatable(true).build();
    wait.add_suffix(&gtk::Image::from_icon_name("go-next-symbolic"));
    own.add(&wait);
    let found = adw::PreferencesGroup::builder().title(t("Found", "Найдены")).build();
    found.set_header_suffix(Some(&gtk::Spinner::builder().spinning(true).build()));
    page.add(&own);
    page.add(&found);
    wait.connect_activated(glib::clone!(#[weak] nav, #[weak] dialog, move |_| follow(&nav, &dialog, json!({"do": "pair", "nearby": true}))));
    let view = wrap(t("Computer Nearby", "Компьютер рядом"), &page);
    nav.push(&view);
    glib::spawn_future_local(glib::clone!(#[weak] nav, #[weak] dialog, async move {
        let mut shown: Vec<String> = vec![];
        while nav.visible_page().as_ref() == Some(&view) && dialog.is_mapped() || shown.is_empty() && dialog.is_mapped() {
            let a = service::ask(json!({"do": "nearby"})).await;
            for d in a["devices"].as_array().into_iter().flatten() {
                let (key, name) = (d[0].as_str().unwrap_or("").to_owned(), d[1].as_str().unwrap_or("").to_owned());
                if shown.contains(&key) { continue }
                let r = adw::ActionRow::builder().title(glib::markup_escape_text(&name)).activatable(true).build();
                r.add_prefix(&gtk::Image::from_icon_name("computer-symbolic"));
                r.connect_activated(glib::clone!(#[weak] nav, #[weak] dialog, #[strong] key, move |_| follow(&nav, &dialog, json!({"do": "join", "key": key}))));
                found.add(&r);
                shown.push(key);
            }
            glib::timeout_future_seconds(1).await;
        }
    }));
}

/// Runs one pairing from start to end on pages of its own. Closing the dialog cancels it.
fn follow(nav: &adw::NavigationView, dialog: &adw::Dialog, request: Value) {
    let bin = adw::Bin::new();
    bin.set_child(Some(&message("network-transmit-receive-symbolic", t("One moment…", "Секунду…"), "", None)));
    let page = wrap(t("Add a Device", "Добавить устройство"), &bin);
    nav.push(&page);
    let (to, from) = service::talk(request);
    let close = to.clone();
    page.connect_hidden(move |_| { close.close(); });
    dialog.connect_closed(glib::clone!(#[strong] to, move |_| { to.close(); }));
    glib::spawn_future_local(glib::clone!(#[weak] dialog, async move {
        let mut over = false;
        loop {
            // The service has gone in the middle of it.
            let a = match from.recv().await { Ok(a) => a, Err(_) if over || to.is_closed() => return, Err(_) => json!({"is": "error", "message": "stopped"}) };
            over |= matches!(text(&a, "is"), "done" | "error");
            let next = match text(&a, "is") {
                "invite" if text(&a, "url").is_empty() => message("computer-symbolic", t("Waiting", "Ждём"), t("Pick this computer on the other one within 2 minutes.", "Выберите этот компьютер на другом в течение 2 минут."), None),
                "invite" => invite(text(&a, "url")),
                "compare" => compare(&a, &to, &bin),
                "done" => { let b = gtk::Button::builder().label(t("Done", "Готово")).halign(gtk::Align::Center).css_classes(["pill", "suggested-action"]).build(); b.connect_clicked(glib::clone!(#[weak] dialog, move |_| { dialog.close(); })); message("emblem-ok-symbolic", &format!("{} {}", t("Paired with", "Сопряжено:"), text(&a, "name")), t("Copy something on either device and paste it on the other.", "Скопируйте что-нибудь на одном и вставьте на другом."), Some(b.upcast_ref())) }
                "error" => message("dialog-warning-symbolic", t("It didn’t work", "Не получилось"), &known::say(text(&a, "message"), crate::words::russian()), None),
                _ => continue,
            };
            bin.set_child(Some(&next));
        }
    }));
}

fn compare(a: &Value, to: &async_channel::Sender<Value>, bin: &adw::Bin) -> adw::StatusPage {
    let (name, limited, adds) = (text(a, "name").to_owned(), a["limited"] == true, a["adds"] == true);
    let body = if limited && adds { t("It joins as a server: it gets only what you send to it.", "Подключается как сервер: получает только то, что вы ему отправите.").to_owned() }
        else { let n = devices(a["devices"].as_u64().unwrap_or(2)); if crate::words::russian() { format!("Буфер станет общим, включая пароли: {n}.") } else { format!("{n} will share the clipboard, passwords included.") } };
    let digits = gtk::Label::builder().label(text(a, "digits")).css_classes(["title-1", "numeric"]).selectable(true).build();
    let (no, yes) = (gtk::Button::builder().label(t("Decline", "Отклонить")).css_classes(["pill"]).build(), gtk::Button::builder().label(t("Pair", "Сопрячь")).css_classes(["pill", "suggested-action"]).build());
    let row = gtk::Box::builder().spacing(12).halign(gtk::Align::Center).homogeneous(true).build();
    row.append(&no);
    row.append(&yes);
    let all = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(24).build();
    all.append(&digits);
    all.append(&row);
    // The page goes at once, or it would show our own "no" as a failure.
    no.connect_clicked(glib::clone!(#[strong] to, #[weak] bin, move |_| {
        let _ = to.try_send(json!({"do": "answer", "yes": false}));
        let _ = bin.activate_action("navigation.pop", None);
    }));
    yes.connect_clicked(glib::clone!(#[strong] to, #[weak] bin, #[strong] name, move |b| {
        b.set_sensitive(false);
        glib::spawn_future_local(glib::clone!(#[strong] to, #[weak] bin, #[weak] b, #[strong] name, async move {
            if !verify::owner().await { return b.set_sensitive(true) }
            let _ = to.try_send(json!({"do": "answer", "yes": true}));
            bin.set_child(Some(&message("network-transmit-receive-symbolic", &format!("{} {name}", t("Now confirm on", "Теперь подтвердите на")), "", None)));
        }));
    }));
    message("dialog-password-symbolic", &format!("{} {name}?", t("The same code on", "Тот же код на")), &body, Some(all.upcast_ref()))
}

fn invite(url: &str) -> adw::StatusPage {
    let all = gtk::Box::builder().orientation(gtk::Orientation::Vertical).spacing(18).halign(gtk::Align::Center).build();
    if let Some(t) = code(url) {
        let p = gtk::Picture::builder().paintable(&t).width_request(240).height_request(240).can_shrink(false).build();
        p.update_property(&[gtk::accessible::Property::Label(crate::words::t("Pairing code", "Код для сопряжения"))]);
        all.append(&p);
    }
    let copy = gtk::Button::builder().label(t("Copy Invite", "Скопировать приглашение")).halign(gtk::Align::Center).css_classes(["pill"]).build();
    let url = url.to_owned();
    copy.connect_clicked(move |b| {
        // A secret for five minutes: clipboard lists shouldn't keep it, nor other devices get it.
        let text = gdk::ContentProvider::for_bytes("text/plain;charset=utf-8", &glib::Bytes::from(url.as_bytes()));
        let own = gdk::ContentProvider::for_bytes("application/x-syncliko", &glib::Bytes::from_static(b"1"));
        let secret = gdk::ContentProvider::for_bytes("x-kde-passwordManagerHint", &glib::Bytes::from_static(b"secret"));
        let _ = b.clipboard().set_content(Some(&gdk::ContentProvider::new_union(&[text, own, secret])));
        b.set_label(t("Copied", "Скопировано"));
    });
    all.append(&copy);
    let p = message("", t("Scan this code", "Отсканируйте код"), t("With Syncliko on your phone. It works once, for 5 minutes; don’t show it to others.", "В Syncliko на телефоне. Код действует один раз и 5 минут, никому его не показывайте."), Some(all.upcast_ref()));
    p.set_icon_name(None);
    p.add_css_class("compact");
    p
}

fn code(url: &str) -> Option<gdk::MemoryTexture> {
    let q = qrcode::QrCode::with_error_correction_level(url, qrcode::EcLevel::M).ok()?;
    let (n, cells, scale) = (q.width(), q.to_colors(), 6);
    let side = (n + 8) * scale;
    let mut pixels = vec![255u8; side * side * 3];
    for y in 0..n * scale { for x in 0..n * scale { if cells[y / scale * n + x / scale] == qrcode::Color::Dark { let i = ((y + 4 * scale) * side + x + 4 * scale) * 3; pixels[i..i + 3].fill(0) } } }
    Some(gdk::MemoryTexture::new(side as i32, side as i32, gdk::MemoryFormat::R8g8b8, &glib::Bytes::from_owned(pixels), side * 3))
}
