package com.syncliko.network

import java.nio.ByteBuffer

enum class PairError(internal val code: String = "failed") {
    /** The text isn't an invite, or it's our own. */
    BAD_INVITE,
    /** Nobody answered at any of the addresses. */
    UNREACHABLE,
    /** The code is closed, expired or used already. */
    EXPIRED("expired"),
    BUSY("busy"),
    DECLINED("declined"),
    /** Both devices are in networks of their own: [Node.join] with `separate`, or let one of them leave first. */
    TWO_NETWORKS("twoNetworks"),
    /** Somebody may be in the middle. */
    SUSPICIOUS("mismatch"),
    LOST,
    /** This device may not add others. */
    NOT_ALLOWED,
    /** The same as [Refused.FULL] and [Refused.KEY_FAILED]. */
    FULL,
    KEY_FAILED,
    /** The user has to choose a network first; see [Event.Choice]. */
    CHOICE("choice");

    internal companion object {
        fun of(code: String) = entries.firstOrNull { it.code == code && code != "failed" } ?: LOST
    }
}

/** `syncliko://pair/<base32>`: what a QR code or a pasted link carries. */
class Invite(val key: Id, val token: ByteArray, val port: Int, val hosts: List<String>) {
    /** For a QR code. The usual text is in capitals, which take less room there. */
    fun url(): String {
        val hosts = hosts.map { it.encodeToByteArray() }.filter { h -> h.size in 1..255 && h.all { it >= 0 } }
        val out = ByteBuffer.allocate(HOSTS_AT + hosts.sumOf { it.size + 1 })
        out.put(Protocol.VERSION.toByte()).put(key.bytes).put(token).putShort(port.toShort())
        for (h in hosts) out.put(h.size.toByte()).put(h)
        return SCHEME + base32(out.array())
    }

    companion object {
        private const val SCHEME = "syncliko://pair/"
        private const val HOSTS_AT = 1 + 32 + 16 + 2

        /** Null for anything but an invite of this version. */
        fun parse(text: String): Invite? {
            val trimmed = text.trim()
            if (!trimmed.startsWith(SCHEME)) return null
            val b = unbase32(trimmed.substring(SCHEME.length)) ?: return null
            if (b.size < HOSTS_AT || b[0].toInt() != Protocol.VERSION) return null
            val port = (b[49].toInt() and 0xFF shl 8) or (b[50].toInt() and 0xFF)
            val hosts = mutableListOf<String>()
            var at = HOSTS_AT
            while (at < b.size) {
                val end = at + 1 + (b[at].toInt() and 0xFF)
                if (end == at + 1 || end > b.size) return null
                val host = b.copyOfRange(at + 1, end)
                if (host.any { it <= 32 || it.toInt() == 127 }) return null
                hosts += host.decodeToString()
                at = end
            }
            return if (port == 0) null else Invite(Id(b.copyOfRange(1, 33)), b.copyOfRange(33, 49), port, hosts)
        }
    }
}

private const val ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

private fun base32(bytes: ByteArray) = buildString {
    var buffer = 0
    var bits = 0
    for (b in bytes) {
        buffer = buffer shl 8 or (b.toInt() and 0xFF)
        bits += 8
        while (bits >= 5) { bits -= 5; append(ALPHABET[buffer shr bits and 31]) }
        buffer = buffer and (1 shl bits) - 1
    }
    if (bits > 0) append(ALPHABET[buffer shl 5 - bits and 31])
}

private fun unbase32(text: String): ByteArray? {
    val out = ByteBuffer.allocate(text.length * 5 / 8)
    var buffer = 0
    var bits = 0
    for (c in text) {
        // By hand: to uppercase() a few other letters become A to Z, too.
        val value = ALPHABET.indexOf(if (c in 'a'..'z') c - 32 else c)
        if (value < 0) return null
        buffer = buffer shl 5 or value
        bits += 5
        if (bits >= 8) { bits -= 8; out.put((buffer shr bits).toByte()); buffer = buffer and (1 shl bits) - 1 }
    }
    return out.array().takeIf { buffer == 0 && bits < 5 }
}

/**
 * What both sides of a pairing compute (§5). They commit to random numbers before revealing them, so nobody can search for a
 * key that yields a wanted code.
 */
internal object PairMath {
    const val INVITE = 0
    const val COMPARE = 1

    fun commit(joiner: Id, inviter: Id, nonce: ByteArray) = sha256("commit".encodeToByteArray(), joiner.bytes, inviter.bytes, nonce)

    /** Everything both sides have seen. [start] and [answer] are the headers as sent. */
    fun transcript(how: Int, joiner: Id, inviter: Id, start: ByteArray, answer: ByteArray, joinerNonce: ByteArray, inviterNonce: ByteArray) =
        sha256("syncliko-pair-2".encodeToByteArray(), byteArrayOf(how.toByte()), joiner.bytes, inviter.bytes, sha256(start), sha256(answer), joinerNonce, inviterNonce)

    /** The six digits both screens show, as "123 456". */
    fun digits(transcript: ByteArray): String {
        val n = java.lang.Long.remainderUnsigned(ByteBuffer.wrap(sha256("sas".encodeToByteArray(), transcript)).long, 1_000_000)
        // Not String.format: it writes the digits of the phone's language (Arabic, Persian…), and the others show 0-9.
        return n.toString().padStart(6, '0').let { it.take(3) + " " + it.takeLast(3) }
    }

    fun joinerProof(token: ByteArray, transcript: ByteArray) = hmac256(token, "J".encodeToByteArray(), transcript)
    fun inviterProof(token: ByteArray, transcript: ByteArray) = hmac256(token, "I".encodeToByteArray(), transcript)
}

/** How a device describes itself while pairing. [net] is the network it would add the other one to. */
internal data class Card(val name: String, val os: String, val headless: Boolean, val net: Id?, val devices: Int)

internal class PairingFailed(val why: PairError) : Exception(why.name)

/** The joining side of a pairing with an invite, without the connection it runs on. A phone never invites: nobody can call it. */
internal class Pairing(
    private val invite: Invite,
    private val me: Id,
    val mine: Card,
    /** We didn't say that we have networks. If the other one has none, the user chooses before anything is revealed. */
    private val asks: Boolean = false,
) {
    private val nonce = randomBytes(32)
    private var transcript: ByteArray? = null
    /** The first message. */
    val start = Message(PairStart(b64(PairMath.commit(me, invite.key, nonce)), mine.devices, mine.headless, "invite", mine.name, mine.net?.toString(), mine.os, Protocol.VERSION))
    var other = Card("", "", false, null, 0)
        private set
    /** The other side has shown that it knows the token. Only now do we show the digits. */
    var isProven = false
        private set
    var saidYes = false
    var heardYes = false

    val hasAnswer get() = transcript != null
    val digits: String get() = PairMath.digits(checkNotNull(transcript))
    /** Whether this side adds the other one. With no network yet, the inviting side starts one. */
    val adds: Boolean get() = mine.net != null && other.net == null
    val confirm get() = PairConfirm(mine.net?.toString())

    fun answered(m: PairNonce, raw: ByteArray): PairReveal {
        if (hasAnswer) throw PairingFailed(PairError.SUSPICIOUS)
        val theirs = Id.parse(m.nonce) ?: throw PairingFailed(PairError.SUSPICIOUS)
        other = Card(cleanName(m.name), cleanName(m.os), m.headless, m.net?.let { Id.parse(it) ?: throw PairingFailed(PairError.SUSPICIOUS) }, m.devices)
        if (mine.net != null && other.net != null && mine.net != other.net) throw PairingFailed(PairError.TWO_NETWORKS)
        if (asks && other.net == null) throw PairingFailed(PairError.CHOICE)
        val t = PairMath.transcript(PairMath.INVITE, me, invite.key, start.encode().header, raw, nonce, theirs.bytes)
        transcript = t
        return PairReveal(b64(nonce), b64(PairMath.joinerProof(invite.token, t)))
    }

    fun pending(m: PairPending) {
        val t = transcript
        val proof = m.proof?.let(::unb64)
        if (t == null || isProven || proof == null || !same(proof, PairMath.inviterProof(invite.token, t))) throw PairingFailed(PairError.SUSPICIOUS)
        isProven = true
    }

    /** The other side agrees. If it only now started its network, this is where we hear its name. */
    fun confirmed(m: PairConfirm) {
        if (!isProven) throw PairingFailed(PairError.SUSPICIOUS)
        if (!adds && other.net == null) other = other.copy(net = Id.parse(m.net))
        heardYes = true
    }

    /** The user decided whether the other one gets everything by itself, whatever it asked for. */
    fun decide(limited: Boolean) { other = other.copy(headless = limited) }
}
