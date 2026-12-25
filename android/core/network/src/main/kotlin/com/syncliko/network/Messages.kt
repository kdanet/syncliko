package com.syncliko.network

import com.syncliko.protocol.Frame
import kotlinx.serialization.KSerializer
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlin.reflect.KClass

/** The constants of protocol v2. The specification is docs/network/protocol-draft.md. */
object Protocol {
    const val VERSION = 2
    const val ALPN = "syncliko/2"
    const val DEFAULT_PORT = 47833
    /** What the app looks for on the local network; see [Node.found]. */
    const val SERVICE = "_syncliko-net._tcp"
    const val CHUNK_SIZE = 262_144
    const val MAX_CLIP_SIZE = 20 * 1_048_576
    /** A copy is delivered while it is younger than this, over all hops together. */
    const val FRESH_MS = 120_000L
}

/** The JSON header of a frame. Properties are in alphabetical order, so the JSON is sorted. Whatever is missing has a default. */
sealed interface Header

@Serializable
internal data class Hello(
    val appVersion: String = "", val current: Current? = null, val deviceName: String = "", val features: List<String> = emptyList(), val highest: Long = 0,
    /** Types of images it can show besides PNG and JPEG. */
    val images: List<String> = emptyList(),
    /** `auto`, `ask` or `paused`. */
    val mode: String = "", val now: Long = 0, val os: String = "", val protocolVersion: Int = 0, val run: String = "", val seq: Long = 0,
) : Header

// The first two messages of a pairing carry the same description of the sender.
@Serializable internal data class PairStart(val commit: String = "", val devices: Int = 0, val headless: Boolean = false, val how: String = "", val name: String = "", val net: String? = null, val os: String = "", val v: Int = 0) : Header
@Serializable internal data class PairNonce(val devices: Int = 0, val headless: Boolean = false, val name: String = "", val net: String? = null, val nonce: String = "", val os: String = "") : Header
@Serializable internal data class PairReveal(val nonce: String = "", val proof: String? = null) : Header
@Serializable internal data class PairPending(val proof: String? = null) : Header
@Serializable internal data class PairConfirm(val net: String? = null) : Header
@Serializable internal data class PairAbort(val reason: String = "") : Header
@Serializable internal data class Bye(val reason: String = "") : Header
@Serializable internal data class ClipChunk(val id: String = "", val offset: Long = 0) : Header
@Serializable internal data class Ack(val device: String = "", val id: String = "") : Header
@Serializable internal data class Want(val id: String = "", val offset: Long = 0) : Header
@Serializable internal data class Ping(val t: Long = 0) : Header
@Serializable internal data class Pong(val t: Long = 0) : Header
@Serializable internal data class RequestLatest(val any: Boolean = false, val since: Long = 0) : Header
@Serializable internal data class AskClip(val command: String = "") : Header
@Serializable internal data class FileOffer(val id: String = "", val mime: String = "", val name: String = "", val size: Long? = null) : Header
@Serializable internal data class FileAccept(val id: String = "", val offset: Long = 0) : Header
@Serializable internal data class FileChunk(val id: String = "", val offset: Long = 0) : Header
@Serializable internal data class FileEnd(val id: String = "", val sha256: String = "", val size: Long = 0) : Header
@Serializable internal data class FileProgress(val id: String = "", val offset: Long = 0) : Header
@Serializable internal data class FileDone(val id: String = "") : Header
@Serializable internal data class FileCancel(val id: String = "", val reason: String = "") : Header
@Serializable internal data class NetSummary(val count: Int = 0, val digest: String = "", val net: String = "")
@Serializable internal data class NetState(val nets: List<NetSummary> = emptyList()) : Header
@Serializable internal data class NetStatement(val sig: String = "") : Header
@Serializable internal class NetDone : Header
@Serializable internal data class Peers(val peers: List<Peer> = emptyList()) : Header
@Serializable internal data class Peer(val endpoints: List<Endpoint> = emptyList(), val key: String = "", val name: String = "", val os: String = "", val seen: Long = 0)
@Serializable internal data class NetInvite(val net: String = "") : Header
@Serializable internal data class ErrorMessage(val code: String = "", val message: String = "") : Header

/** Where a device may be reached. [kind] is `lan` or `overlay` (Tailscale and the like). */
@Serializable data class Endpoint(val host: String = "", val kind: String = "", val port: Int = 0)

/** [raw] is the header as it was sent, for the hashes of a pairing. */
internal class Message(val header: Header, val payload: ByteArray = Frame.EMPTY, val raw: ByteArray = Frame.EMPTY) {
    fun encode(): Frame = kindOf(header).frame(header, payload)

    private class Kind<T : Header>(val code: Int, val type: KClass<T>, val serializer: KSerializer<T>) {
        @Suppress("UNCHECKED_CAST") // chosen by the class of the header
        fun frame(header: Header, payload: ByteArray) = Frame(code, json.encodeToString(serializer, header as T).encodeToByteArray(), payload)
    }

    companion object {
        internal val json = Json {
            ignoreUnknownKeys = true
            explicitNulls = false
            encodeDefaults = true
        }

        private val kinds = listOf(
            Kind(0x01, Hello::class, Hello.serializer()),
            Kind(0x04, PairStart::class, PairStart.serializer()),
            Kind(0x05, PairNonce::class, PairNonce.serializer()),
            Kind(0x06, PairReveal::class, PairReveal.serializer()),
            Kind(0x07, PairPending::class, PairPending.serializer()),
            Kind(0x08, PairConfirm::class, PairConfirm.serializer()),
            Kind(0x09, PairAbort::class, PairAbort.serializer()),
            Kind(0x0A, Bye::class, Bye.serializer()),
            Kind(0x10, ClipHeader::class, ClipHeader.serializer()),
            Kind(0x11, ClipChunk::class, ClipChunk.serializer()),
            Kind(0x12, Ack::class, Ack.serializer()),
            Kind(0x13, Want::class, Want.serializer()),
            Kind(0x20, Ping::class, Ping.serializer()),
            Kind(0x21, Pong::class, Pong.serializer()),
            Kind(0x30, RequestLatest::class, RequestLatest.serializer()),
            Kind(0x32, AskClip::class, AskClip.serializer()),
            Kind(0x40, FileOffer::class, FileOffer.serializer()),
            Kind(0x41, FileAccept::class, FileAccept.serializer()),
            Kind(0x42, FileChunk::class, FileChunk.serializer()),
            Kind(0x43, FileEnd::class, FileEnd.serializer()),
            Kind(0x44, FileProgress::class, FileProgress.serializer()),
            Kind(0x45, FileDone::class, FileDone.serializer()),
            Kind(0x46, FileCancel::class, FileCancel.serializer()),
            Kind(0x50, NetState::class, NetState.serializer()),
            Kind(0x51, NetStatement::class, NetStatement.serializer()),
            Kind(0x52, NetDone::class, NetDone.serializer()),
            Kind(0x53, Peers::class, Peers.serializer()),
            Kind(0x54, NetInvite::class, NetInvite.serializer()),
            Kind(0x7F, ErrorMessage::class, ErrorMessage.serializer()),
        )
        private val byCode = kinds.associateBy { it.code }
        private val byType = kinds.associateBy { it.type }
        private fun kindOf(header: Header) = byType.getValue(header::class)

        /** Throws [BadMessage] for what this version can't read; the connection goes on without it. */
        fun decode(frame: Frame): Message {
            val name = "0x" + frame.rawType.toString(16).padStart(2, '0')
            val kind = byCode[frame.rawType] ?: throw BadMessage("unknownType", name)
            val header = try {
                json.decodeFromString(kind.serializer, frame.header.decodeToString())
            } catch (_: IllegalArgumentException) { // a SerializationException is one, too
                throw BadMessage("badFrame", name)
            }
            return Message(header, frame.payload, frame.header)
        }
    }
}

internal class BadMessage(val code: String, message: String) : Exception(message)
