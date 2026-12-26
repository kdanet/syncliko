//! Looks for a newer Syncliko among the releases on GitHub. The request says nothing but the version that asks. Nothing is downloaded or installed:
//! the user gets the page of the release. The same as windows/src/Syncliko.Window.Core/Updates.cs.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// What a release has to have for us. There are releases for other systems only.
const ASSET: &str = if cfg!(target_arch = "aarch64") { "syncliko-linux-arm64.tar.gz" } else { "syncliko-linux-amd64.tar.gz" };
const RELEASES: &str = "https://api.github.com/repos/kdanet/syncliko/releases?per_page=30";
const HOUR: u64 = 3_600_000;

/// updates.json, next to the state of the service.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Memory {
    pub automatic: bool,
    /// When GitHub answered last.
    pub checked: u64,
    pub available: Option<String>,
    /// The version there was a notification about: one is enough.
    pub told: Option<String>,
}

impl Default for Memory { fn default() -> Memory { Memory { automatic: true, checked: 0, available: None, told: None } } }

fn file(state: &Path) -> PathBuf { state.join("updates.json") }

impl Memory {
    pub fn read(state: &Path) -> Memory { std::fs::read(file(state)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default() }

    /// Reads it anew first: the window may have changed the switch meanwhile.
    pub fn change(state: &Path, how: impl FnOnce(&mut Memory)) -> io::Result<Memory> {
        let mut m = Memory::read(state);
        how(&mut m);
        std::fs::create_dir_all(state)?;
        let new = file(state).with_extension(format!("{}.new", std::process::id()));
        std::fs::write(&new, serde_json::to_vec(&m)?)?;
        std::fs::rename(new, file(state))?;
        Ok(m)
    }

    /// Gone once it is installed.
    pub fn newer(&self) -> Option<&str> { self.available.as_deref().filter(|v| is_newer(v, VERSION)) }

    /// At most once a day, or some hours after a failure at `tried`.
    fn is_due(&self, now: u64, tried: u64) -> bool {
        let within = |then: u64, hours: u64| now >= then && now - then < hours * HOUR; // the clock may have been wrong then
        self.automatic && !within(self.checked, 24) && !within(tried, 4)
    }
}

pub fn page(version: &str) -> String { format!("https://github.com/kdanet/syncliko/releases/tag/v{version}") }

/// Asks GitHub now.
pub async fn check(state: &Path) -> io::Result<Memory> {
    let releases = tokio::task::spawn_blocking(fetch).await.map_err(io::Error::other)??;
    let found = newest(&releases, VERSION, ASSET)?;
    Memory::change(state, |m| (m.available, m.checked) = (found, syncliko_net::sys::wall()))
}

fn fetch() -> io::Result<Vec<u8>> {
    let agent: ureq::Agent = ureq::Agent::config_builder().timeout_global(Some(Duration::from_secs(20))).https_only(true).user_agent(format!("Syncliko/{VERSION} (Linux)")).build().into();
    let mut answer = agent.get(RELEASES).header("Accept", "application/vnd.github+json").call().map_err(io::Error::other)?;
    answer.body_mut().with_config().limit(8 << 20).read_to_vec().map_err(io::Error::other)
}

/// For as long as the agent runs: tells about each new version once.
#[cfg(target_os = "linux")]
pub async fn watch(state: PathBuf, tell: tokio::sync::mpsc::UnboundedSender<String>) {
    let mut tried = 0;
    // Not while everything starts.
    let mut wait = Duration::from_secs(20);
    loop {
        tokio::time::sleep(wait).await;
        wait = Duration::from_secs(3600);
        let now = syncliko_net::sys::wall();
        let mut m = Memory::read(&state);
        if m.is_due(now, tried) {
            tried = now;
            match check(&state).await { Ok(new) => m = new, Err(e) => eprintln!("Looking for updates: {e}") }
        }
        if !m.automatic || m.newer().is_none() || m.told == m.available { continue }
        let Some(v) = m.available else { continue };
        let _ = Memory::change(&state, |m| m.told = Some(v.clone()));
        if tell.send(v).is_err() { return }
    }
}

/// The newest release for us, if it is newer than this one. Only who has a beta hears of betas.
fn newest(releases: &[u8], version: &str, asset: &str) -> io::Result<Option<String>> {
    let all: Vec<Value> = serde_json::from_slice(releases)?;
    let has_beta = parts(version).is_some_and(|p| p.3 != FINAL);
    let mut newest: Option<&str> = None;
    for r in &all {
        let Some(v) = r["tag_name"].as_str().and_then(|t| t.strip_prefix('v')) else { continue };
        let Some(p) = parts(v) else { continue };
        if r["draft"] == true || (p.3 != FINAL || r["prerelease"] == true) && !has_beta { continue }
        if !r["assets"].as_array().is_some_and(|a| a.iter().any(|a| a["name"] == asset)) { continue }
        if is_newer(v, newest.unwrap_or(version)) { newest = Some(v) }
    }
    Ok(newest.map(str::to_owned))
}

const FINAL: u32 = u32::MAX;

/// 1.2.3, or 1.2.3-beta.4 for what comes before it. Nothing else is a version, so nothing else gets into an address.
fn parts(version: &str) -> Option<(u32, u32, u32, u32)> {
    let number = |s: &str| (matches!(s.len(), 1..=6) && s.bytes().all(|b| b.is_ascii_digit())).then(|| s.parse().ok()).flatten();
    let (numbers, beta) = match version.split_once('-') { Some((n, b)) => (n, number(b.strip_prefix("beta.")?)?), None => (version, FINAL) };
    let mut n = numbers.split('.').map(number);
    let all = (n.next()??, n.next()??, n.next()??, beta);
    n.next().is_none().then_some(all)
}

fn is_newer(a: &str, than: &str) -> bool { matches!((parts(a), parts(than)), (Some(x), Some(y)) if x > y) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn order() {
        let all = ["0.6.0", "0.7.0-beta.1", "0.7.0-beta.2", "0.7.0-beta.10", "0.7.0", "0.7.1-beta.1", "0.7.1", "0.10.0", "1.0.0"];
        for (i, a) in all.iter().enumerate() { for (j, b) in all.iter().enumerate() { assert_eq!(is_newer(a, b), i > j, "{a} {b}") } }
        for odd in ["", "1", "1.0", "1.0.0.0", "v1.0.0", "1.0.0-rc.1", "1.0.0-beta", "1.0.0 ", "1.0.0\n", "1.0.0/../x", "+1.0.0", "٩.0.0", "9999999.0.0"] { assert!(!is_newer(odd, "0.1.0"), "{odd}") }
        assert!(parts(VERSION).is_some());
    }

    fn release(tag: &str, asset: &str, draft: bool, prerelease: bool) -> Value { serde_json::json!({"tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": [{"name": "SHA256SUMS"}, {"name": asset}]}) }

    #[test]
    fn what_counts() {
        let find = |version: &str, all: Vec<Value>| newest(&serde_json::to_vec(&all).unwrap(), version, "x").unwrap();
        let plain = |tag: &str| release(tag, "x", false, false);
        assert_eq!(find("0.7.0", vec![plain("v0.7.1"), plain("v0.8.0"), plain("v0.7.0")]).as_deref(), Some("0.8.0"));
        assert_eq!(find("0.8.0", vec![plain("v0.8.0"), plain("v0.7.0")]), None);
        assert_eq!(find("0.7.0", vec![release("v0.8.0", "Syncliko.dmg", false, false)]), None); // for the Mac only
        assert_eq!(find("0.7.0", vec![release("v0.8.0", "x", true, false), release("v0.8.1-beta.1", "x", false, true), plain("v0.8.2-beta.1"), release("v0.8.3", "x", false, true), plain("nightly"), serde_json::json!({})]), None);
        // Whoever has a beta gets the next one, and the final version
        assert_eq!(find("0.7.0-beta.1", vec![release("v0.7.0-beta.2", "x", false, true), plain("v0.6.1")]).as_deref(), Some("0.7.0-beta.2"));
        assert_eq!(find("0.7.0-beta.1", vec![release("v0.7.0-beta.2", "x", false, true), plain("v0.7.0")]).as_deref(), Some("0.7.0"));
        assert!(newest(br#"{"message":"rate limit"}"#, "0.7.0", "x").is_err());
    }

    #[test]
    fn once_a_day() {
        let m = Memory { checked: 100 * HOUR, ..Memory::default() };
        assert!(Memory::default().is_due(100 * HOUR, 0));
        assert!(!Memory::default().is_due(101 * HOUR, 100 * HOUR));
        assert!(!m.is_due(123 * HOUR, 100 * HOUR));
        assert!(m.is_due(125 * HOUR, 100 * HOUR));
        assert!(m.is_due(50 * HOUR, 100 * HOUR));
        assert!(!Memory { automatic: false, ..m }.is_due(125 * HOUR, 0));
    }

    #[test]
    fn remembers() {
        let state = std::env::temp_dir().join(format!("syncliko-updates-{}", std::process::id()));
        assert_eq!(Memory::read(&state), Memory::default());
        Memory::change(&state, |m| m.automatic = false).unwrap();
        Memory::change(&state, |m| m.available = Some("999.0.0".into())).unwrap();
        let m = Memory::read(&state);
        assert_eq!((m.automatic, m.newer()), (false, Some("999.0.0")));
        assert_eq!(std::fs::read_dir(&state).unwrap().count(), 1);
        std::fs::remove_dir_all(state).unwrap();
    }
}
