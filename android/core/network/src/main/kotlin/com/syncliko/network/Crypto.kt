package com.syncliko.network

import java.security.GeneralSecurityException
import java.security.KeyFactory
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.X509EncodedKeySpec
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * 32 bytes that name a device, a statement or a network. A device is the SHA-256 of the public key (SubjectPublicKeyInfo) it
 * uses for TLS. Compared by the raw bytes, as everywhere in the protocol.
 */
class Id(val bytes: ByteArray) : Comparable<Id> {
    init { require(bytes.size == 32) { "an id has 32 bytes" } }

    private val text = b64(bytes)

    /** The first eight characters, for lists in clip headers. */
    val short: String get() = text.take(8)

    // Not Arrays.compareUnsigned: Android has it only since 13.
    override fun compareTo(other: Id): Int {
        for (i in bytes.indices) {
            val difference = (bytes[i].toInt() and 0xFF) - (other.bytes[i].toInt() and 0xFF)
            if (difference != 0) return difference
        }
        return 0
    }

    override fun equals(other: Any?) = other is Id && bytes.contentEquals(other.bytes)
    override fun hashCode() = bytes.contentHashCode()
    /** base64url, as in every message. */
    override fun toString() = text

    companion object {
        fun parse(text: String?): Id? = text?.let(::unb64)?.takeIf { it.size == 32 }?.let(::Id)
        fun ofKey(spki: ByteArray) = Id(sha256(spki))
    }
}

/**
 * This device's long-lived P-384 key with its self-signed certificate. On the phone the key stays in Android Keystore, so it's
 * only ever used, never read. It has to allow SHA-384 for [sign] and "none" for TLS, where Conscrypt brings a finished digest.
 *
 * The certificate should have a neutral name: anybody who connects can read it.
 */
interface Identity {
    val privateKey: PrivateKey
    val certificate: X509Certificate

    val spki: ByteArray get() = spkiOf(certificate)
    val key: Id get() = Id.ofKey(spki)

    /** Keystore fails now and then: this may throw a [GeneralSecurityException]. */
    fun sign(message: ByteArray): ByteArray = Signature.getInstance("SHA384withECDSA").run {
        initSign(privateKey)
        update(message)
        sign()
    }
}

internal fun b64(bytes: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

/** Null unless [text] is exactly what [b64] writes: Java would also take padding and stray bits, which the others refuse. */
internal fun unb64(text: String): ByteArray? =
    try { Base64.getUrlDecoder().decode(text).takeIf { b64(it) == text } } catch (_: IllegalArgumentException) { null }

internal fun sha256(vararg parts: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").run {
    parts.forEach(::update)
    digest()
}

internal fun hmac256(key: ByteArray, vararg parts: ByteArray): ByteArray = Mac.getInstance("HmacSHA256").run {
    init(SecretKeySpec(key, "HmacSHA256"))
    parts.forEach(::update)
    doFinal()
}

/** Takes the same time wherever the first difference is, for secrets. */
internal fun same(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

private val random = SecureRandom()
internal fun randomBytes(size: Int): ByteArray = ByteArray(size).also(random::nextBytes)

internal fun hex(bytes: ByteArray): String = buildString(bytes.size * 2) {
    for (b in bytes) append("0123456789abcdef"[b.toInt() shr 4 and 15]).append("0123456789abcdef"[b.toInt() and 15])
}

/** What precedes the point in the SubjectPublicKeyInfo of a P-384 key, and the mark of an uncompressed point. */
private val P384 = intArrayOf(
    0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00, 0x04,
).map { it.toByte() }.toByteArray()

/** Checks a DER signature. The kind of key is read from the SPKI; one this version doesn't know verifies nothing. */
internal fun verify(spki: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
    if (spki.size != 23 + 97 || !spki.copyOf(P384.size).contentEquals(P384) || !isStrictSignature(signature)) return false
    return try {
        Signature.getInstance("SHA384withECDSA").run {
            initVerify(KeyFactory.getInstance("EC").generatePublic(X509EncodedKeySpec(spki)))
            update(message)
            verify(signature)
        }
    } catch (_: GeneralSecurityException) {
        false
    }
}

/** Two whole numbers in their only right form. Java takes others too, and then we'd keep and pass on what the others refuse. */
private fun isStrictSignature(signature: ByteArray): Boolean = try {
    val whole = Der(signature)
    val numbers = whole.next(0x30).inside()
    repeat(2) {
        val n = numbers.next(0x02)
        val first = signature[n.from].toInt()
        if (first < 0 || first == 0 && n.to - n.from > 1 && signature[n.from + 1] >= 0) return false
    }
    whole.isAtEnd && numbers.isAtEnd
} catch (_: IllegalArgumentException) {
    false
}

/** The public key exactly as the certificate has it: its hash is who the device is, so it isn't left to Java to write it anew. */
internal fun spkiOf(certificate: X509Certificate): ByteArray {
    val fields = Der(certificate.encoded).next(0x30).inside().next(0x30).inside()
    if (fields.peek() == 0xa0) fields.next(0xa0) // version
    fields.next(0x02) // serial number
    repeat(4) { fields.next(0x30) } // signature algorithm, issuer, validity, subject
    return fields.next(0x30).whole()
}

/** Just enough DER to find things in it. Throws [IllegalArgumentException] for anything else. */
private class Der(private val bytes: ByteArray, private var at: Int = 0, private val end: Int = bytes.size) {
    val isAtEnd get() = at == end

    class Element(private val bytes: ByteArray, private val start: Int, val from: Int, val to: Int) {
        fun inside() = Der(bytes, from, to)
        fun whole() = bytes.copyOfRange(start, to)
    }

    private fun byte(): Int { require(at < end) { "cut off" }; return bytes[at++].toInt() and 0xFF }
    fun peek(): Int { require(at < end) { "cut off" }; return bytes[at].toInt() and 0xFF }

    /** The next element, which has to be of the kind [tag] and not empty. */
    fun next(tag: Int): Element {
        val start = at
        require(byte() == tag) { "unexpected element" }
        var length = byte()
        if (length >= 0x80) {
            val size = length and 0x7F
            require(size in 1..3) { "bad length" }
            length = 0
            repeat(size) { length = length shl 8 or byte() }
            require(length >= 0x80 && length shr 8 * (size - 1) != 0) { "bad length" }
        }
        require(length in 1..end - at) { "bad length" }
        val from = at
        at += length
        return Element(bytes, start, from, at)
    }
}
