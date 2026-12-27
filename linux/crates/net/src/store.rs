//! What a device remembers: its key, its networks, addresses. Two files only their owner can read.

use crate::sys;
use crate::tls::Identity;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use syncliko_protocol::crypto::{Key, b64, sha256, unb64, unb64_32};
use syncliko_protocol::messages::Endpoint;
use syncliko_protocol::network::Network;
use syncliko_protocol::statement::Statement;

#[derive(Serialize, Deserialize)]
struct SavedIdentity { key: String, certificate: String, #[serde(default)] machine: Option<String> }

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
struct SavedState { name: Option<String>, port: Option<u16>, highest: u64, paused: bool, networks: Vec<SavedNetwork>, devices: BTreeMap<String, Known> }

#[derive(Serialize, Deserialize)]
struct SavedNetwork { id: String, statements: Vec<(String, String)> }

/// What we know about a device besides the statements.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Known { pub name: String, pub os: String, pub endpoints: Vec<Endpoint>, pub seen: u64, /** Nothing goes there or comes from there. */ pub off: bool, /** A network it let us into, but whose statements we haven't got yet. */ pub promised: Option<String> }

pub struct Store { folder: PathBuf, pub name: Option<String>, pub port: Option<u16>, pub highest: u64, pub paused: bool, pub networks: Vec<Network>, pub known: BTreeMap<Key, Known> }

/// Replaces a file only its owner can read, as a whole.
pub fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let temporary = path.with_extension("new");
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    let mut f = options.open(&temporary)?;
    f.write_all(bytes)?;
    f.sync_all()?;
    std::fs::rename(temporary, path)
}

impl Store {
    /// Opens the folder, making the key on the first start. A key that came from another machine, with a copied home directory, is
    /// replaced: two devices with one key would throw each other out for ever.
    pub fn open(folder: &Path) -> io::Result<(Store, Identity)> {
        std::fs::create_dir_all(folder)?;
        #[cfg(unix)]
        std::fs::set_permissions(folder, std::os::unix::fs::PermissionsExt::from_mode(0o700))?;
        let machine = sys::machine_id().map(|id| b64(sha256(&[b"syncliko-machine", id.as_bytes()])));
        let path = folder.join("identity.json");
        let saved: Option<SavedIdentity> = match std::fs::read(&path) {
            // A damaged key is reported, not replaced: a new one means pairing everything again.
            Ok(bytes) => Some(serde_json::from_slice(&bytes)?),
            Err(e) if e.kind() == io::ErrorKind::NotFound => None,
            Err(e) => return Err(e),
        };
        let copied = saved.as_ref().is_some_and(|s| s.machine.is_some() && machine.is_some() && s.machine != machine);
        let identity = match saved.filter(|_| !copied) {
            Some(s) => unb64(&s.key).zip(unb64(&s.certificate)).and_then(|(k, c)| Identity::load(k, c)).ok_or_else(|| io::Error::other("identity.json is damaged"))?,
            None => {
                let new = Identity::generate();
                write_private(&path, &serde_json::to_vec_pretty(&SavedIdentity { key: b64(&new.pkcs8), certificate: b64(&new.certificate), machine })?)?;
                new
            }
        };
        let mut store = Store { folder: folder.into(), name: None, port: None, highest: 0, paused: false, networks: vec![], known: BTreeMap::new() };
        if !copied { match std::fs::read(folder.join("state.json")) {
            Ok(bytes) => {
                let s: SavedState = serde_json::from_slice(&bytes)?;
                (store.name, store.port, store.highest, store.paused) = (s.name, s.port, s.highest, s.paused);
                for n in s.networks {
                    let Some(id) = unb64_32(&n.id) else { continue };
                    let mut net = Network::unknown(id);
                    net.take(n.statements.iter().filter_map(|(p, s)| Statement::parse(unb64(p)?, unb64(s)?)));
                    if !net.is_empty() { store.networks.push(net) }
                }
                for id in s.devices.values().filter_map(|d| unb64_32(d.promised.as_deref()?)) { if !store.networks.iter().any(|n| n.id == id) { store.networks.push(Network::unknown(id)) } }
                store.known = s.devices.into_iter().filter_map(|(k, d)| Some((Key::parse(&k)?, d))).collect();
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(e),
        } } else { store.save()? }
        Ok((store, identity))
    }

    pub fn save(&self) -> io::Result<()> {
        let state = SavedState {
            name: self.name.clone(), port: self.port, highest: self.highest, paused: self.paused,
            networks: self.networks.iter().map(|n| SavedNetwork { id: b64(n.id), statements: n.statements().map(|s| (b64(&s.bytes), b64(&s.signature))).collect() }).collect(),
            devices: self.known.iter().map(|(k, d)| (k.to_string(), d.clone())).collect(),
        };
        write_private(&self.folder.join("state.json"), &serde_json::to_vec_pretty(&state)?)
    }
}
