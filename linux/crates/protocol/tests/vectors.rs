//! The rule vectors come from docs/network/model.py, which only names keys and ids. Here they get real keys and signatures, and are
//! written to protocol/network-vectors.json for every other implementation: `SYNCLIKO_WRITE_VECTORS=1 cargo test`.

use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use syncliko_protocol::{clip::*, crypto::*, network::*, pairing::*, statement::*};

fn root() -> PathBuf { PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../..") }
fn read(path: &str) -> Value { serde_json::from_slice(&std::fs::read(root().join(path)).unwrap()).unwrap() }
fn text(v: &Value) -> &str { v.as_str().unwrap() }

fn build(case: &Value) -> (Hash, Vec<Statement>, BTreeMap<String, SoftKey>) {
    let mut keys: BTreeMap<String, SoftKey> = BTreeMap::new();
    let mut ids: BTreeMap<String, Hash> = BTreeMap::new();
    let mut out = vec![];
    for s in case["statements"].as_array().unwrap() {
        for name in ["by", "key"].iter().filter_map(|k| s[k].as_str()).chain(s["targets"].as_array().into_iter().flatten().map(text)) {
            keys.entry(name.into()).or_insert_with(|| SoftKey::from_pkcs8(&SoftKey::generate_pkcs8()).unwrap());
        }
        let id = |v: &Value| { let t = v.as_str().unwrap_or("none"); ids.get(t).copied().unwrap_or_else(|| sha256(&[t.as_bytes()])) };
        let set = |v: &Value| v.as_array().into_iter().flatten().map(id).collect::<BTreeSet<_>>();
        let by = &keys[text(&s["by"])];
        let net = id(&case["network"]);
        let made = match text(&s["kind"]) {
            "start" => Statement::start(by, text(&s["key"]), "test"),
            "add" => {
                let role = if s["role"] == "full" { Role::Full } else { Role::Limited };
                Statement::add(by, net, id(&s["via"]), keys[text(&s["key"])].spki(), role, &set(&s["after"]), text(&s["key"]), "test")
            }
            _ => {
                let targets = s["targets"].as_array().unwrap().iter().map(|t| keys[text(t)].key()).collect();
                Statement::remove(by, net, id(&s["via"]), &targets, &set(&s["keep"]))
            }
        };
        ids.insert(text(&s["id"]).into(), made.id);
        out.push(made);
    }
    (ids[text(&case["network"])], out, keys)
}

fn members(net: &Network) -> BTreeMap<String, String> {
    net.view().members.values().map(|m| (m.name.clone(), if m.role == Role::Full { "full" } else { "limited" }.into())).collect()
}

#[test]
fn the_rule_agrees_with_the_model() {
    let mut written = vec![];
    for case in read("linux/crates/protocol/tests/rule-vectors.json").as_array().unwrap() {
        let (id, statements, _) = build(case);
        let want: BTreeMap<String, String> = serde_json::from_value(case["members"].clone()).unwrap();
        for order in [statements.clone(), statements.iter().rev().cloned().collect()] {
            let mut net = Network::unknown(id);
            net.take(order);
            assert_eq!(members(&net), want, "{}", case["name"]);
        }
        let mut net = Network::unknown(id);
        for s in statements.iter().rev().chain(&statements).chain(&statements) { net.take([s.clone()]); }
        let mut whole = Network::unknown(id);
        whole.take(statements.clone());
        written.push(json!({
            "name": case["name"], "network": b64(id), "members": want, "digest": b64(whole.digest()),
            "statements": statements.iter().map(|s| json!({"id": b64(s.id), "payload": b64(&s.bytes), "signature": b64(&s.signature), "kept": whole.statements().any(|k| k.id == s.id)})).collect::<Vec<_>>(),
        }));
    }
    let (j, i) = (Key([1; 32]), Key([2; 32]));
    let (nj, ni, token) = ([3; 32], [4; 32], [5u8; 16]);
    let (start, answer) = (br#"{"v":2}"#, br#"{"os":"linux"}"#);
    let pairing: Vec<Value> = [How::Invite, How::Compare].into_iter().map(|how| {
        let t = transcript(how, j, i, start, answer, &nj, &ni);
        json!({"how": how as u8, "joiner": j.to_string(), "inviter": i.to_string(), "joinerNonce": b64(nj), "inviterNonce": b64(ni), "token": b64(token),
            "startHeader": String::from_utf8_lossy(start), "answerHeader": String::from_utf8_lossy(answer), "commit": b64(commit(j, i, &nj)),
            "transcript": b64(t), "digits": digits(&t), "joinerProof": b64(joiner_proof(&token, &t)), "inviterProof": b64(inviter_proof(&token, &t))})
    }).collect();
    let invite = Invite { key: i, token, port: 47833, hosts: vec!["192.168.1.20".into(), "pc.tail1234.ts.net".into()] };
    let new = json!({"protocolVersion": 2, "networks": written, "pairing": pairing,
        "invites": [{"url": invite.url(), "key": i.to_string(), "token": b64(token), "port": 47833, "hosts": invite.hosts}],
        "links": (["https://a.example/x", " HTTP://a.example ", "https://", "https://user@:80/", "see https://a.example", "ftp://a.example"].map(|t| json!({"text": t, "isLink": is_link(t)}))),
    });
    if std::env::var_os("SYNCLIKO_WRITE_VECTORS").is_some() {
        std::fs::write(root().join("protocol/network-vectors.json"), serde_json::to_string_pretty(&new).unwrap() + "\n").unwrap();
    }
}

/// What the other implementations are held to, too.
#[test]
fn reads_the_shared_vectors() {
    let v = read("protocol/network-vectors.json");
    for case in v["networks"].as_array().unwrap() {
        let id = unb64_32(text(&case["network"])).unwrap();
        let mut net = Network::unknown(id);
        let all: Vec<Statement> = case["statements"].as_array().unwrap().iter().map(|s| {
            let st = Statement::parse(unb64(text(&s["payload"])).unwrap(), unb64(text(&s["signature"])).unwrap()).unwrap();
            assert_eq!(b64(st.id), text(&s["id"]));
            st
        }).collect();
        net.take(all.into_iter().rev());
        assert_eq!(serde_json::to_value(members(&net)).unwrap(), case["members"], "{}", case["name"]);
        assert_eq!(b64(net.digest()), text(&case["digest"]), "{}", case["name"]);
    }
    for p in v["pairing"].as_array().unwrap() {
        let how = if p["how"] == 0 { How::Invite } else { How::Compare };
        let (j, i) = (Key::parse(text(&p["joiner"])).unwrap(), Key::parse(text(&p["inviter"])).unwrap());
        let (nj, ni) = (unb64_32(text(&p["joinerNonce"])).unwrap(), unb64_32(text(&p["inviterNonce"])).unwrap());
        assert_eq!(b64(commit(j, i, &nj)), text(&p["commit"]));
        let t = transcript(how, j, i, text(&p["startHeader"]).as_bytes(), text(&p["answerHeader"]).as_bytes(), &nj, &ni);
        assert_eq!((b64(t), digits(&t)), (text(&p["transcript"]).into(), text(&p["digits"]).into()));
    }
    for i in v["invites"].as_array().unwrap() {
        let invite = Invite::parse(text(&i["url"])).unwrap();
        assert_eq!((invite.key.to_string(), invite.port), (text(&i["key"]).into(), 47833));
        assert_eq!(json!(invite.hosts), i["hosts"]);
        assert_eq!(invite.url(), text(&i["url"]));
    }
    for l in v["links"].as_array().unwrap() { assert_eq!(json!(is_link(text(&l["text"]))), l["isLink"], "{l}"); }
}

#[test]
fn a_network_made_with_the_api() {
    let key = || SoftKey::from_pkcs8(&SoftKey::generate_pkcs8()).unwrap();
    let (mac, phone, pc, x, y) = (key(), key(), key(), key(), key());
    let mut on_mac = Network::start(&mac, "Mac \"mini\"", "macos");
    on_mac.add(&mac, phone.spki(), Role::Full, "Pixel", "android").unwrap();
    let copy = |n: &Network| { let mut c = Network::unknown(n.id); c.take(n.statements().cloned()); c };
    let mut on_phone = copy(&on_mac);
    on_phone.add(&phone, pc.spki(), Role::Full, "PC", "linux").unwrap();
    let mut on_pc = copy(&on_phone);
    // The PC shows the Mac, which has never heard of it, why it belongs.
    on_mac.take(on_pc.proof(pc.key(), mac.key()).into_iter().cloned());
    assert_eq!(on_mac.view().role(pc.key()), Some(Role::Full));
    // The phone is stolen and adds a laptop, which adds another one and is hidden by a removal.
    on_phone.add(&phone, x.spki(), Role::Full, "X", "?").unwrap();
    let mut on_x = copy(&on_phone);
    let hidden = on_x.add(&x, y.spki(), Role::Full, "Y", "?").unwrap();
    on_pc.take(on_phone.statements().cloned());
    let removal = on_pc.remove(&pc, &BTreeSet::from([phone.key(), x.key()])).unwrap();
    on_pc.take(on_x.statements().filter(|s| s.id == hidden).cloned());
    assert_eq!(members(&on_pc).into_keys().collect::<Vec<_>>(), ["Mac 'mini'", "PC"]);
    assert_eq!(on_pc.view().removed_by(phone.key()), Some(pc.key()));
    // Told to the phone, it knows that it's out, and by whom.
    assert!(on_pc.proof(pc.key(), phone.key()).iter().any(|s| s.id == removal));
    assert_eq!(on_phone.view().role(phone.key()), Some(Role::Full));
    on_phone.take(on_pc.proof(pc.key(), phone.key()).into_iter().cloned());
    assert_eq!(on_phone.view().role(phone.key()), None);
    assert_eq!(on_phone.add(&phone, y.spki(), Role::Full, "Y", "?"), Err(Refused::NotAllowed));
    // A changed byte isn't signed.
    let mut s = on_pc.statements().find(|s| s.id == removal).unwrap().clone();
    let n = s.bytes.len(); s.bytes[n - 5] ^= 1;
    let forged = Statement::parse(s.bytes, s.signature).unwrap();
    assert!(on_mac.take([forged]).is_empty());
}

#[test]
fn a_limited_device_changes_nothing_but_can_leave() {
    let key = || SoftKey::from_pkcs8(&SoftKey::generate_pkcs8()).unwrap();
    let (mac, vps) = (key(), key());
    let mut net = Network::start(&mac, "Mac", "macos");
    net.add(&mac, vps.spki(), Role::Limited, "vps", "linux").unwrap();
    assert_eq!(net.add(&vps, key().spki(), Role::Full, "X", ""), Err(Refused::NotAllowed));
    assert_eq!(net.remove(&vps, &BTreeSet::from([mac.key()])), Err(Refused::NotAllowed));
    net.remove(&vps, &BTreeSet::from([vps.key()])).unwrap();
    assert_eq!(members(&net).into_keys().collect::<Vec<_>>(), ["Mac"]);
}

#[test]
fn the_order_of_clips() {
    const HOUR: u64 = 3_600_000;
    let (mut mac, mut phone, mut pc) = (Order::default(), Order::default(), Order::default());
    pc.copied("X", "pc", 5 * HOUR, 1_000); // its clock is five hours ahead
    let y = phone.copied("Y", "phone", 60_000, 60_000);
    assert!(mac.received(y, "phone", "Y", 0, 60_000));
    let (a, b) = (phone.current(61_000), pc.current(61_000));
    assert!(phone.learn(pc.highest) && pc.learn(phone.highest));
    let raised = phone.settle(b.as_ref(), 61_000).expect("the younger copy moves up");
    assert_eq!(pc.settle(a.as_ref(), 61_000), None);
    assert!(pc.received(raised, "phone", "Y", 1_000, 61_000));
    mac.learn(phone.highest); // told at once
    let w = mac.copied("W", "mac", 70_000, 70_000);
    assert!(phone.received(w, "mac", "W", 0, 70_000) && pc.received(w, "mac", "W", 0, 70_000));
    assert!(!mac.received(y, "phone", "Y", 0, 70_000), "an old copy that arrives late goes to Recent only");
    assert!(!mac.learn(u64::MAX));
}

#[test]
fn a_full_network_still_removes() {
    let key = || SoftKey::from_pkcs8(&SoftKey::generate_pkcs8()).unwrap();
    let (mac, thief) = (key(), key());
    let mut net = Network::start(&mac, "Mac", "macos");
    net.add(&mac, thief.spki(), Role::Full, "Old", "linux").unwrap();
    while !net.is_full() { net.add(&mac, key().spki(), Role::Limited, "x", "").unwrap(); }
    let mut other = Network::unknown(net.id);
    other.take(net.statements().cloned());
    net.remove(&mac, &BTreeSet::from([thief.key()])).unwrap();
    assert_eq!(net.add(&mac, key().spki(), Role::Full, "y", ""), Err(Refused::Full));
    // The other devices hear of it, and so does this one after a restart.
    assert_eq!(other.take(net.statements().cloned()).len(), 1);
    let mut again = Network::unknown(net.id);
    again.take(net.statements().cloned());
    for n in [&other, &again] { assert_eq!((n.view().role(thief.key()), n.digest()), (None, net.digest())) }
}
