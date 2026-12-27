//! Bonjour (§1). A device announces itself under a random name, with a tag per network that only members can recognise.

use mdns_sd::{ServiceDaemon, ServiceEvent, ServiceInfo};
use std::net::IpAddr;
use syncliko_protocol::crypto::{Hash, b64, random, sha256};
use tokio::sync::mpsc;

#[derive(Clone, Debug, PartialEq)]
pub struct Found { pub instance: String, pub addresses: Vec<IpAddr>, pub port: u16, pub tags: Vec<String>, /** The device's name while it is open for pairing. */ pub pairing: Option<String>, pub key: Option<String> }

pub struct Discovery { daemon: ServiceDaemon, instance: String, port: u16 }

pub fn tag(net: &Hash, instance: &str) -> String { b64(sha256(&[b"tag", net, instance.as_bytes()]))[..12].to_owned() }

const TYPE: &str = "_syncliko-net._tcp.local.";

impl Discovery {
    pub fn start(port: u16, found: mpsc::UnboundedSender<Found>) -> Option<Discovery> {
        let daemon = ServiceDaemon::new().ok()?;
        let instance = b64(random::<9>()).replace(['-', '_'], "x");
        let events = daemon.browse(TYPE).ok()?;
        let own = format!("{instance}.{TYPE}");
        tokio::spawn(async move {
            while let Ok(e) = events.recv_async().await {
                let ServiceEvent::ServiceResolved(i) = e else { continue };
                if i.get_fullname() == own { continue }
                let text = |k: &str| i.get_property_val_str(k).map(str::to_owned);
                let f = Found {
                    instance: i.get_fullname().trim_end_matches(TYPE).trim_end_matches('.').to_owned(), addresses: i.get_addresses().iter().map(|a| a.to_ip_addr()).collect::<std::collections::BTreeSet<_>>().into_iter().collect(), port: i.get_port(),
                    tags: text("t").unwrap_or_default().split(',').filter(|t| !t.is_empty()).map(str::to_owned).collect(),
                    pairing: text("p").filter(|p| p == "1").and_then(|_| text("n")), key: text("k"),
                };
                if found.send(f).is_err() { break }
            }
        });
        Some(Discovery { daemon, instance, port })
    }

    /// Announces the device, again whenever something changes.
    pub fn announce(&self, nets: &[Hash], pairing: Option<(&str, String)>) {
        let tags = nets.iter().map(|n| tag(n, &self.instance)).collect::<Vec<_>>().join(",");
        let mut p = vec![("v", "2".to_owned()), ("t", tags)];
        if let Some((name, key)) = pairing { p.extend([("p", "1".to_owned()), ("n", name.to_owned()), ("k", key)]) }
        let host = format!("{}.local.", self.instance);
        if let Ok(info) = ServiceInfo::new(TYPE, &self.instance, &host, "", self.port, &p[..]) { let _ = self.daemon.register(info.enable_addr_auto()); }
    }

    pub fn stop(&self) { let _ = self.daemon.shutdown(); }
}
