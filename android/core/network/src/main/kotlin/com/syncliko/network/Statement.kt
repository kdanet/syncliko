package com.syncliko.network

import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException

enum class Role { LIMITED, FULL }

internal sealed interface Body {
    class Start(val spki: ByteArray, val name: String, val os: String) : Body
    class Add(val spki: ByteArray, val role: Role, val after: Set<Id>, val name: String, val os: String) : Body
    class Remove(val targets: Set<Id>, val keep: Set<Id>) : Body
    /** From a newer version. Kept and passed on, but it counts for nothing. */
    data object Unknown : Body
}

/** Signed statements: "I started this network", "I added this device", "these are out" (§2). */
internal class Statement private constructor(
    val id: Id,
    val net: Id,
    val by: Id,
    /** The signer's own start or add, by which it may sign. Its own id for a start. */
    val via: Id,
    val body: Body,
    /** Exactly what was signed. */
    val bytes: ByteArray,
    val signature: ByteArray,
) {
    /** The device a start or an add lets in. */
    class Entry(val key: Id, val spki: ByteArray, val role: Role, val name: String, val os: String)

    val entry: Entry? = when (body) {
        is Body.Start -> Entry(by, body.spki, Role.FULL, body.name, body.os)
        is Body.Add -> Entry(Id.ofKey(body.spki), body.spki, body.role, body.name, body.os)
        else -> null
    }

    val isAdd get() = body is Body.Add

    fun isSignedBy(spki: ByteArray) = Id.ofKey(spki) == by && verify(spki, CONTEXT + bytes, signature)

    companion object {
        const val MAX_BYTES = 65_536
        private val CONTEXT = "syncliko-net-2\u0000".encodeToByteArray()

        fun start(signer: Identity, name: String, os: String) =
            sign(signer, "start", b64(signer.spki), cleanName(name), cleanName(os), b64(randomBytes(16)))

        fun add(signer: Identity, net: Id, via: Id, spki: ByteArray, role: Role, after: Set<Id>, name: String, os: String) = sign(
            signer, "add", "$net", "${signer.key}", "$via", b64(spki), if (role == Role.FULL) "full" else "limited", list(after),
            cleanName(name), cleanName(os), b64(randomBytes(16)),
        )

        fun remove(signer: Identity, net: Id, via: Id, targets: Set<Id>, keep: Set<Id>) =
            sign(signer, "remove", "$net", "${signer.key}", "$via", list(targets), list(keep), b64(randomBytes(16)))

        private fun list(ids: Set<Id>) = ids.sorted().joinToString(",")
        private fun unlist(text: String): Set<Id>? =
            if (text.isEmpty()) emptySet() else text.split(',').map { Id.parse(it) ?: return null }.toSet()

        /** Nothing in [parts] needs escaping: names are clean, and the rest is base64. */
        private fun sign(signer: Identity, vararg parts: String): Statement {
            val bytes = parts.joinToString(",", "[", "]") { "\"$it\"" }.encodeToByteArray()
            return checkNotNull(parse(bytes, signer.sign(CONTEXT + bytes))) { "what we sign can be read" }
        }

        /** Reads the bytes. Says nothing about the signature: see [isSignedBy]. */
        fun parse(bytes: ByteArray, signature: ByteArray): Statement? {
            val p = strings(bytes) ?: return null
            val id = Id(sha256(bytes))
            if (p.firstOrNull() == "start") {
                if (p.size < 5) return null
                val spki = unb64(p[1]) ?: return null
                return Statement(id, id, Id.ofKey(spki), id, Body.Start(spki, p[2], p[3]), bytes, signature)
            }
            if (p.size < 4) return null
            val net = Id.parse(p[1]) ?: return null
            val by = Id.parse(p[2]) ?: return null
            val via = Id.parse(p[3]) ?: return null
            val body = when (p[0]) {
                "add" -> {
                    if (p.size < 10) return null
                    val role = when (p[5]) { "full" -> Role.FULL; "limited" -> Role.LIMITED; else -> return null }
                    Body.Add(unb64(p[4]) ?: return null, role, unlist(p[6]) ?: return null, p[7], p[8])
                }
                "remove" -> {
                    if (p.size < 7) return null
                    Body.Remove(unlist(p[4]) ?: return null, unlist(p[5]) ?: return null)
                }
                else -> Body.Unknown
            }
            return Statement(id, net, by, via, body, bytes, signature)
        }

        /**
         * A JSON array of strings without escapes, so there is only one way to read it in any language. By hand, because the
         * usual parser is more generous: it would take line breaks in a string, or broken UTF-8.
         */
        private fun strings(bytes: ByteArray): List<String>? {
            if (bytes.size > MAX_BYTES) return null
            val text = try { Charsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString() } catch (_: CharacterCodingException) { return null }
            if ('\\' in text) return null
            var at = 0
            fun next(): Char? { while (at < text.length && text[at] in " \t\r\n") at++; return text.getOrNull(at++) }
            if (next() != '[') return null
            val out = mutableListOf<String>()
            var c = next()
            if (c != ']') while (true) {
                if (c != '"') return null
                val end = text.indexOf('"', at)
                if (end < 0) return null
                out += text.substring(at, end).also { s -> if (s.any { it < ' ' }) return null }
                at = end + 1
                when (next()) { ',' -> c = next(); ']' -> break; else -> return null }
            }
            return out.takeIf { next() == null }
        }
    }
}

/** Names travel in statements without anything that JSON would escape or a terminal would act on. At most 64 bytes. */
internal fun cleanName(name: String): String {
    val out = StringBuilder()
    var size = 0
    // Through UTF-8 and back: half an emoji can't be encoded.
    for (c in name.trim().encodeToByteArray().decodeToString().codePoints().toArray()) {
        if (Character.getType(c) == Character.CONTROL.toInt()) continue
        size += when { c < 0x80 -> 1; c < 0x800 -> 2; c < 0x10000 -> 3; else -> 4 }
        if (size > 64) break
        out.appendCodePoint(when (c) { '"'.code -> '\''.code; '\\'.code -> '/'.code; else -> c })
    }
    return out.toString().ifEmpty { "?" }
}
