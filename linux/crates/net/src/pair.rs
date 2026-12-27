//! The steps of a pairing (§5), without the connection it runs on.

use syncliko_protocol::crypto::{Hash, Key, b64, random, unb64, unb64_32};
use syncliko_protocol::messages::{Message, PairConfirm, PairNonce, PairPending, PairReveal, PairStart};
use syncliko_protocol::pairing::{How, commit, digits, inviter_proof, joiner_proof, proof_matches, transcript};

/// Whom to pair with.
#[derive(Clone, Debug)]
pub enum Joining { /** The text of an invite. */ Invite(String), /** A device from the list of those open for pairing. */ Nearby(Key) }

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PairError { /** Not an invite. */ BadInvite, /** Nobody answered. */ Unreachable, /** Closed, expired or used already. */ Expired, Busy, Declined, /** Both devices are in networks of their own. */ TwoNetworks, /** Somebody may be in the middle. */ Suspicious, Lost, NotAllowed }

impl std::fmt::Display for PairError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            PairError::BadInvite => "this isn't a Syncliko invite",
            PairError::Unreachable => "the other device can't be reached",
            PairError::Expired => "the code has expired or was used already",
            PairError::Busy => "the other device is pairing with somebody else",
            PairError::Declined => "declined on the other device",
            PairError::TwoNetworks => "both devices already belong to different networks; let one of them leave its network first",
            PairError::Suspicious => "the check failed: somebody may be interfering. Start again with a new code",
            PairError::Lost => "the connection was lost",
            PairError::NotAllowed => "this device may not add others",
        })
    }
}
impl std::error::Error for PairError {}

impl PairError {
    pub fn code(self) -> &'static str {
        match self { PairError::Expired => "expired", PairError::Busy => "busy", PairError::Declined => "declined", PairError::TwoNetworks => "twoNetworks", PairError::Suspicious => "mismatch", _ => "failed" }
    }
    pub fn from_code(code: &str) -> PairError {
        match code { "expired" => PairError::Expired, "busy" => PairError::Busy, "declined" => PairError::Declined, "twoNetworks" => PairError::TwoNetworks, "mismatch" => PairError::Suspicious, _ => PairError::Lost }
    }
}

/// How a device describes itself while pairing.
#[derive(Clone, Debug, Default)]
pub struct Card { pub name: String, pub os: String, pub headless: bool, pub net: Option<Hash>, pub devices: u32 }

pub struct Pairing {
    pub joiner: bool, how: How, me: Key, peer: Key, token: Option<Vec<u8>>, nonce: Hash, theirs: Option<Hash>, commit: Hash,
    start: Vec<u8>, answer: Vec<u8>, transcript: Option<Hash>, pub mine: Card, pub other: Card,
    pub said_yes: bool, pub heard_yes: bool,
}

impl Pairing {
    /// The joining side: returns the first message as well.
    pub fn join(how: How, me: Key, peer: Key, token: Option<Vec<u8>>, mine: Card) -> (Pairing, Message) {
        let nonce = random();
        let c = commit(me, peer, &nonce);
        let m = Message::PairStart(PairStart {
            commit: b64(c), devices: mine.devices, headless: mine.headless, how: if how == How::Invite { "invite" } else { "compare" }.into(), name: mine.name.clone(),
            net: mine.net.map(b64), os: mine.os.clone(), v: 2,
        });
        let start = m.encode().header;
        (Pairing { joiner: true, how, me, peer, token, nonce, theirs: None, commit: c, start, answer: vec![], transcript: None, mine, other: Card::default(), said_yes: false, heard_yes: false }, m)
    }

    /// The side whose window is open. `how` is what its user chose.
    pub fn answer(how: How, me: Key, peer: Key, token: Option<Vec<u8>>, mine: Card, s: &PairStart, raw: Vec<u8>) -> Result<(Pairing, Message), PairError> {
        if s.how != if how == How::Invite { "invite" } else { "compare" } { return Err(PairError::Expired) }
        let c = unb64_32(&s.commit).ok_or(PairError::Suspicious)?;
        let other = Card { name: s.name.clone(), os: s.os.clone(), headless: s.headless, net: net(&s.net)?, devices: s.devices };
        two(&mine, &other)?;
        let nonce = random();
        let m = Message::PairNonce(PairNonce { devices: mine.devices, headless: mine.headless, name: mine.name.clone(), net: mine.net.map(b64), nonce: b64(nonce), os: mine.os.clone() });
        let answer = m.encode().header;
        Ok((Pairing { joiner: false, how, me, peer, token, nonce, theirs: None, commit: c, start: raw, answer, transcript: None, mine, other, said_yes: false, heard_yes: false }, m))
    }

    fn conclude(&mut self) -> Hash {
        let theirs = self.theirs.expect("both nonces are known");
        let (j, i, nj, ni) = if self.joiner { (self.me, self.peer, self.nonce, theirs) } else { (self.peer, self.me, theirs, self.nonce) };
        let t = transcript(self.how, j, i, &self.start, &self.answer, &nj, &ni);
        self.transcript = Some(t);
        t
    }

    pub fn nonce(&mut self, n: &PairNonce, raw: Vec<u8>) -> Result<Message, PairError> {
        if !self.joiner || self.theirs.is_some() { return Err(PairError::Suspicious) }
        self.other = Card { name: n.name.clone(), os: n.os.clone(), headless: n.headless, net: net(&n.net)?, devices: n.devices };
        two(&self.mine, &self.other)?;
        (self.theirs, self.answer) = (Some(unb64_32(&n.nonce).ok_or(PairError::Suspicious)?), raw);
        let t = self.conclude();
        Ok(Message::PairReveal(PairReveal { nonce: b64(self.nonce), proof: self.token.as_ref().map(|k| b64(joiner_proof(k, &t))) }))
    }

    pub fn reveal(&mut self, r: &PairReveal) -> Result<Message, PairError> {
        if self.joiner || self.theirs.is_some() { return Err(PairError::Suspicious) }
        let n = unb64_32(&r.nonce).ok_or(PairError::Suspicious)?;
        if commit(self.peer, self.me, &n) != self.commit { return Err(PairError::Suspicious) }
        self.theirs = Some(n);
        let t = self.conclude();
        let Some(k) = &self.token else { return Ok(Message::PairPending(PairPending::default())) };
        let proof = r.proof.as_deref().and_then(unb64).unwrap_or_default();
        if !proof_matches(&proof, &joiner_proof(k, &t)) { return Err(PairError::Expired) }
        Ok(Message::PairPending(PairPending { proof: Some(b64(inviter_proof(k, &t))) }))
    }

    pub fn pending(&self, p: &PairPending) -> Result<(), PairError> {
        let t = self.transcript.ok_or(PairError::Suspicious)?;
        let Some(k) = &self.token else { return Ok(()) };
        if proof_matches(&p.proof.as_deref().and_then(unb64).unwrap_or_default(), &inviter_proof(k, &t)) { Ok(()) } else { Err(PairError::Suspicious) }
    }

    pub fn digits(&self) -> String { self.transcript.map(|t| digits(&t)).unwrap_or_default() }
    pub fn is_ready(&self) -> bool { self.transcript.is_some() }

    /// Whether this side adds the other one. With no network yet, the inviting side starts one.
    pub fn adds(&self) -> bool { match (self.mine.net, self.other.net) { (Some(_), None) => true, (None, Some(_)) => false, _ => !self.joiner } }

    pub fn confirm(&self) -> Message { Message::PairConfirm(PairConfirm { net: self.mine.net.map(b64) }) }
}

fn net(text: &Option<String>) -> Result<Option<Hash>, PairError> { text.as_deref().map(|t| unb64_32(t).ok_or(PairError::Suspicious)).transpose() }

fn two(a: &Card, b: &Card) -> Result<(), PairError> { if a.net.is_some() && b.net.is_some() && a.net != b.net { Err(PairError::TwoNetworks) } else { Ok(()) } }
