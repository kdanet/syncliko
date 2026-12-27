//! English and Russian.

use std::sync::OnceLock;

pub fn russian() -> bool {
    static R: OnceLock<bool> = OnceLock::new();
    *R.get_or_init(|| gtk::glib::language_names().first().is_some_and(|l| l.starts_with("ru")))
}

pub fn t(en: &'static str, ru: &'static str) -> &'static str { if russian() { ru } else { en } }

pub fn devices(n: u64) -> String {
    if !russian() { return format!("{n} device{}", if n == 1 { "" } else { "s" }) }
    let word = match (n % 10, n % 100) { (1, m) if m != 11 => "устройство", (2..=4, m) if !(12..=14).contains(&m) => "устройства", _ => "устройств" };
    format!("{n} {word}")
}

pub fn ago(ms: u64) -> String {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64);
    if ms == 0 { return t("not connected yet", "ещё не подключалось").into() }
    let m = now.saturating_sub(ms) / 60_000;
    match (m, russian()) {
        (0, r) => if r { "только что было здесь".into() } else { "here just now".into() },
        (m @ 1..60, r) => if r { format!("было {m} мин назад") } else { format!("here {m} min ago") },
        (m @ 60..1440, r) => if r { format!("было {} ч назад", m / 60) } else { format!("here {} h ago", m / 60) },
        (m, r) => if r { format!("было {} дн. назад", m / 1440) } else { format!("here {} days ago", m / 1440) },
    }
}
