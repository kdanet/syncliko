use std::net::IpAddr;
use std::time::{SystemTime, UNIX_EPOCH};

/// Wall clock in ms.
pub fn wall() -> u64 { SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as u64) }

/// ms on a clock that also runs while the device sleeps. `Instant` stops then on Linux, and an old copy would look fresh after waking.
pub fn running() -> u64 {
    #[cfg(target_os = "linux")]
    const CLOCK: libc::clockid_t = libc::CLOCK_BOOTTIME;
    #[cfg(not(target_os = "linux"))]
    const CLOCK: libc::clockid_t = libc::CLOCK_MONOTONIC; // on macOS this one runs during sleep
    let mut t = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: a valid clock id and a pointer to a timespec that outlives the call.
    unsafe { libc::clock_gettime(CLOCK, &mut t) };
    // Far from zero, so that something older than the last start of the machine has a time, too.
    (1 << 40) + t.tv_sec as u64 * 1000 + t.tv_nsec as u64 / 1_000_000
}

pub fn is_overlay(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(a) => a.octets()[0] == 100 && a.octets()[1] & 0xc0 == 64,
        IpAddr::V6(a) => a.segments()[0] & 0xfe00 == 0xfc00,
    }
}

/// Addresses other devices may reach this one at, those of the local network first. No link-local ones (their scope means nothing
/// elsewhere) and none of the bridges that containers and virtual machines make: they repeat on every machine.
pub fn addresses() -> Vec<IpAddr> {
    let virtual_ = ["docker", "br-", "virbr", "veth", "lxc", "lxd", "podman", "cni", "flannel", "vmnet", "bridge", "utun_"];
    let mut out: Vec<IpAddr> = if_addrs::get_if_addrs().unwrap_or_default().into_iter()
        .filter(|i| !i.is_loopback() && !i.is_link_local() && !virtual_.iter().any(|v| i.name.starts_with(v)))
        .map(|i| i.ip()).collect();
    out.sort_by_key(|ip| (is_overlay(*ip), ip.is_ipv6()));
    out.dedup();
    out
}

/// Identifies this machine, so that a copied home directory is noticed. Only its hash is ever stored.
pub fn machine_id() -> Option<String> {
    for path in ["/etc/machine-id", "/var/lib/dbus/machine-id"] {
        if let Ok(id) = std::fs::read_to_string(path) { if !id.trim().is_empty() { return Some(id.trim().to_owned()) } }
    }
    None
}

pub fn host_name() -> String {
    let mut buffer = [0u8; 256];
    // SAFETY: the buffer is valid for its length and stays zero-terminated.
    unsafe { libc::gethostname(buffer.as_mut_ptr().cast(), buffer.len() - 1) };
    let name = String::from_utf8_lossy(buffer.split(|b| *b == 0).next().unwrap_or(b"")).into_owned();
    let name = name.split('.').next().unwrap_or("").to_owned();
    if name.is_empty() { "Linux".into() } else { name }
}
