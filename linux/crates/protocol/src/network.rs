//! Who belongs to a network: a pure function of its statements (§3). The same rule as docs/network/model.py.

use crate::crypto::{Hash, Key, Signer, sha256};
use crate::statement::{Body, Role, Statement};
use std::collections::{BTreeMap, BTreeSet, HashMap};

pub const MAX_ADDS: usize = 256;
pub const MAX_STATEMENTS: usize = 1024;

#[derive(Clone, Debug)]
pub struct Network { pub id: Hash, statements: BTreeMap<Hash, Statement> }

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Member { pub key: Key, pub role: Role, pub name: String, pub os: String, pub added_by: Key }

/// What the statements say.
pub struct View<'a> {
    net: &'a Network,
    keys: HashMap<Hash, Key>,
    /// Entries that ever made their device full, removals aside.
    ever: BTreeSet<Hash>,
    known: BTreeSet<Key>,
    removals: Vec<&'a Statement>,
    /// Entries that hold.
    valid: BTreeSet<Hash>,
    pub members: BTreeMap<Key, Member>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Refused {
    /// This device may not do that here.
    NotAllowed,
    /// The network can't take more statements. Only a new one helps.
    Full,
}

impl std::fmt::Display for Refused {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Refused::NotAllowed => "this device may not change the network",
            Refused::Full => "the network has too many changes; start a new one",
        })
    }
}
impl std::error::Error for Refused {}

impl Network {
    pub fn start(signer: &impl Signer, name: &str, os: &str) -> Network {
        let s = Statement::start(signer, name, os);
        Network { id: s.id, statements: BTreeMap::from([(s.id, s)]) }
    }

    /// For a device that was just paired and knows only the id. It is filled by [`Network::take`].
    pub fn unknown(id: Hash) -> Network { Network { id, statements: BTreeMap::new() } }

    pub fn statements(&self) -> impl Iterator<Item = &Statement> { self.statements.values() }
    pub fn len(&self) -> usize { self.statements.len() }
    pub fn is_empty(&self) -> bool { self.statements.is_empty() }
    pub fn is_full(&self) -> bool {
        self.statements.len() >= MAX_STATEMENTS || self.statements.values().filter(|s| matches!(s.body, Body::Add { .. })).count() >= MAX_ADDS
    }

    pub fn digest(&self) -> Hash { sha256(&self.statements.keys().map(|id| &id[..]).collect::<Vec<_>>()) }

    /// Takes over what is new and proves itself, whoever brings it, in any order. Returns the new ones.
    pub fn take(&mut self, incoming: impl IntoIterator<Item = Statement>) -> Vec<Hash> {
        let mut pending: Vec<Statement> = incoming.into_iter().filter(|s| s.net == self.id && !self.statements.contains_key(&s.id)).collect();
        let mut taken = vec![];
        loop {
            let view = self.view();
            // Only what may count is kept, so nobody can fill the store with statements that don't.
            let (now, later): (Vec<_>, Vec<_>) = pending.into_iter().partition(|s| view.may_be_kept(s));
            pending = later;
            let before = taken.len();
            for s in now {
                let spki = match &s.body {
                    Body::Start { spki, .. } => Some(spki.clone()),
                    _ => self.statements.get(&s.via).and_then(|e| e.entry()).map(|(_, spki, _)| spki.to_vec()),
                };
                // A removal has to arrive also when there is no room for another device.
                let full = if matches!(s.body, Body::Add { .. }) { self.is_full() } else { self.statements.len() >= MAX_STATEMENTS };
                if full || !spki.is_some_and(|k| s.is_signed_by(&k)) { continue }
                taken.push(s.id);
                self.statements.insert(s.id, s);
            }
            if taken.len() == before { return taken }
        }
    }

    pub fn view(&self) -> View<'_> { View::new(self) }

    /// A person paired a device here, or said that an orphan is theirs.
    pub fn add(&mut self, signer: &impl Signer, spki: &[u8], role: Role, name: &str, os: &str) -> Result<Hash, Refused> {
        if self.is_full() { return Err(Refused::Full) }
        let view = self.view();
        if view.members.get(&signer.key()).map(|m| m.role) != Some(Role::Full) { return Err(Refused::NotAllowed) }
        let key = Key::of_spki(spki);
        let after = view.removals.iter().filter(|r| view.targets(r, key)).map(|r| r.id).collect();
        let via = view.via(signer.key()).ok_or(Refused::NotAllowed)?;
        let s = Statement::add(signer, self.id, via, spki, role, &after, name, os);
        let id = s.id;
        self.statements.insert(id, s);
        Ok(id)
    }

    /// A person removed devices here. `keys` are all that shouldn't stay: the app has shown who would.
    pub fn remove(&mut self, signer: &impl Signer, keys: &BTreeSet<Key>) -> Result<Hash, Refused> {
        if self.statements.len() >= MAX_STATEMENTS { return Err(Refused::Full) }
        let view = self.view();
        let me = signer.key();
        // Also a device that was thrown out or made limited: a thief who strikes first could otherwise not be removed any more.
        let was_full = view.ever.iter().any(|e| view.keys[e] == me);
        if !was_full && !(keys.len() == 1 && keys.contains(&me) && view.known.contains(&me)) { return Err(Refused::NotAllowed) }
        let (targets, keep) = if was_full { view.cut(keys) } else { (keys.clone(), BTreeSet::new()) };
        let via = view.via(me).ok_or(Refused::NotAllowed)?;
        let s = Statement::remove(signer, self.id, via, &targets, &keep);
        let id = s.id;
        self.statements.insert(id, s);
        Ok(id)
    }

    /// What a peer that isn't a member (yet) in our view gets: what our own membership rests on, and why the peer is out.
    pub fn proof(&self, me: Key, peer: Key) -> Vec<&Statement> {
        let view = self.view();
        let mut need: BTreeSet<Hash> = view.keys.iter().filter(|(_, k)| **k == me).map(|(id, _)| *id).collect();
        need.extend(view.removals.iter().filter(|r| view.targets(r, peer) || view.targets(r, me)).map(|r| r.id));
        loop {
            let more: Vec<Hash> = need.iter().filter_map(|id| self.statements.get(id)).map(|s| s.via).filter(|v| !need.contains(v)).collect();
            if more.is_empty() { break }
            need.extend(more);
        }
        need.iter().filter_map(|id| self.statements.get(id)).collect()
    }
}

impl<'a> View<'a> {
    fn new(net: &'a Network) -> View<'a> {
        let all = &net.statements;
        let mut v = View { net, keys: HashMap::new(), ever: BTreeSet::new(), known: BTreeSet::new(), removals: vec![], valid: BTreeSet::new(), members: BTreeMap::new() };
        for s in all.values() { if let Some((key, _, _)) = s.entry() { v.keys.insert(s.id, key); } }
        if all.contains_key(&net.id) { v.ever.insert(net.id); v.valid.insert(net.id); }
        // 1. Everybody who was ever let in as full. A statement counts only under one of its signer's own entries, so pairing a
        //    device again doesn't revive what its key signed before.
        loop {
            let more: Vec<Hash> = all.values().filter(|s| matches!(s.body, Body::Add { role: Role::Full, .. }) && !v.ever.contains(&s.id) && v.may_sign(s)).map(|s| s.id).collect();
            if more.is_empty() { break }
            v.ever.extend(more);
        }
        v.known = v.ever.iter().map(|e| v.keys[e]).chain(all.values().filter(|s| matches!(s.body, Body::Add { .. }) && v.may_sign(s)).map(|s| v.keys[&s.id])).collect();
        // 2. Every removal by one of them counts, for good.
        v.removals = all.values().filter(|s| matches!(&s.body, Body::Remove { .. }) && (v.may_sign(s) || v.leaves(s))).collect();
        // 3. Additions that hold, grown from the start, so two devices can't hold each other up.
        loop {
            let more: Vec<Hash> = all.values().filter(|s| matches!(s.body, Body::Add { .. }) && !v.valid.contains(&s.id) && v.is_backed(s)).map(|s| s.id).collect();
            if more.is_empty() { break }
            v.valid.extend(more);
        }
        // 4. Members have one that nothing ended.
        for id in v.valid.clone() {
            let s = &all[&id];
            if v.ended_by(s).next().is_some() { continue }
            let (key, _, role) = s.entry().expect("an entry");
            let (Body::Start { name, os, .. } | Body::Add { name, os, .. }) = &s.body else { continue };
            let m = Member { key, role, name: name.clone(), os: os.clone(), added_by: s.by };
            match v.members.get(&key) { Some(old) if old.role >= role => {} _ => { v.members.insert(key, m); } }
        }
        v
    }

    fn may_sign(&self, s: &Statement) -> bool { self.ever.contains(&s.via) && self.keys[&s.via] == s.by && s.via != s.id }

    fn leaves(&self, s: &Statement) -> bool {
        matches!(&s.body, Body::Remove { targets, .. } if targets.len() == 1 && targets.contains(&s.by)) && self.known.contains(&s.by) && self.keys.get(&s.via) == Some(&s.by)
    }

    fn may_be_kept(&self, s: &Statement) -> bool {
        matches!(s.body, Body::Start { .. }) && s.id == self.net.id || self.may_sign(s) || self.leaves(s)
    }

    fn targets(&self, r: &Statement, key: Key) -> bool { matches!(&r.body, Body::Remove { targets, .. } if targets.contains(&key)) }

    fn ended_by<'b>(&'b self, e: &'b Statement) -> impl Iterator<Item = &'a Statement> + 'b {
        let key = self.keys[&e.id];
        self.removals.iter().copied().filter(move |r| self.targets(r, key) && !matches!(&e.body, Body::Add { after, .. } if after.contains(&r.id)))
    }

    fn is_backed(&self, a: &Statement) -> bool {
        if !self.valid.contains(&a.via) { return false }
        let e = &self.net.statements[&a.via];
        self.keys[&e.id] == a.by && e.entry().is_some_and(|(_, _, role)| role == Role::Full)
            && self.ended_by(e).all(|r| matches!(&r.body, Body::Remove { keep, .. } if keep.contains(&a.id)))
    }

    /// The entry by which `key` signs: one that holds, else any that ever made it full, else (to leave) whichever it has.
    fn via(&self, key: Key) -> Option<Hash> {
        let own = |id: &&Hash| self.keys[*id] == key;
        self.ever.iter().filter(own).find(|id| self.valid.contains(*id) && self.ended_by(&self.net.statements[*id]).next().is_none())
            .or_else(|| self.ever.iter().find(own))
            .or_else(|| self.keys.iter().find(|(_, k)| **k == key).map(|(id, _)| id)).copied()
    }

    /// The targets and `keep` of a removal of `keys`. Only what the others stand on is kept: anything else the removed ones signed may
    /// hide a device nobody has seen.
    fn cut(&self, keys: &BTreeSet<Key>) -> (BTreeSet<Key>, BTreeSet<Hash>) {
        let all = &self.net.statements;
        let mut need: BTreeSet<Hash> = self.valid.iter().copied()
            .filter(|id| { let k = self.keys[id]; self.members.contains_key(&k) && !keys.contains(&k) && self.ended_by(&all[id]).next().is_none() }).collect();
        loop {
            let more: Vec<Hash> = need.iter().map(|id| all[id].via).filter(|v| !need.contains(v)).collect();
            if more.is_empty() { break }
            need.extend(more);
        }
        let adds = || need.iter().map(|id| &all[id]).filter(|s| matches!(s.body, Body::Add { .. }));
        let mut targets = keys.clone();
        targets.extend(adds().map(|a| a.by).filter(|by| !self.members.contains_key(by)));
        let keep = adds().filter(|a| targets.contains(&a.by)).map(|a| a.id).collect();
        (targets, keep)
    }

    /// Let in once, never removed, and still out because the device that added them is. The app asks "Are these yours?".
    pub fn orphans(&self) -> Vec<Member> {
        let mut once = BTreeSet::new();
        self.net.statements.values().filter_map(|s| {
            let (key, _, role) = s.entry()?;
            if !self.known.contains(&key) || self.members.contains_key(&key) || self.removals.iter().any(|r| self.targets(r, key)) { return None }
            let (Body::Start { name, os, .. } | Body::Add { name, os, .. }) = &s.body else { return None };
            Some(Member { key, role, name: name.clone(), os: os.clone(), added_by: s.by })
        }).filter(|m| once.insert(m.key)).collect()
    }

    pub fn role(&self, key: Key) -> Option<Role> { self.members.get(&key).map(|m| m.role) }

    /// Named in the statements at all, removed or not.
    pub fn knows(&self, key: Key) -> bool { self.known.contains(&key) }

    pub fn spki(&self, key: Key) -> Option<&'a [u8]> {
        self.net.statements.values().find_map(|s| s.entry().filter(|(k, _, _)| *k == key).map(|(_, spki, _)| spki))
    }

    /// Who removed `key`, for the message on the removed device.
    pub fn removed_by(&self, key: Key) -> Option<Key> { self.removals.iter().find(|r| self.targets(r, key)).map(|r| r.by) }
}
