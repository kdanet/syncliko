//! Whether it's really the user who adds or removes a device: polkit asks for the password or a fingerprint. It keeps a passer-by from an unlocked computer,
//! no more, so where polkit isn't set up nobody is kept from anything.

use gtk::gio;

const ACTION: &str = "io.github.kdanet.Syncliko.manage";

pub async fn owner() -> bool {
    gio::spawn_blocking(|| {
        // A build that isn't installed as a package brings no action to ask for.
        if !std::path::Path::new("/usr/share/polkit-1/actions/io.github.kdanet.Syncliko.policy").exists() { return true }
        let asked = std::process::Command::new("pkcheck").args(["--action-id", ACTION, "--process", &std::process::id().to_string(), "--allow-user-interaction"]).output();
        // 1: no, 3: the question was closed. Anything else means that there is nobody to ask it.
        !matches!(asked.ok().and_then(|o| o.status.code()), Some(1 | 3))
    }).await.unwrap_or(true)
}
