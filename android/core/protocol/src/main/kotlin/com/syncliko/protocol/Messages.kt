package com.syncliko.protocol

import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

// Header types. Properties are declared in alphabetical order so the encoded JSON has sorted keys,
// byte-identical to the Swift encoder (PROTOCOL.md §2) and to protocol/vectors.json.

@Serializable
enum class Platform {
    @SerialName("macos") MACOS,
    @SerialName("android") ANDROID,
    /** One that this version doesn't know. It can still sync. */
    @SerialName("other") OTHER,
}

@Serializable
data class Hello(
    val appVersion: String,
    val deviceId: String,
    val deviceName: String,
    /** What this device can do beyond the first version of the protocol (see [Feature]). Null from versions before 0.5. */
    val features: List<String>? = null,
    /**
     * For moving on to protocol 2 without pairing again (0.6), ignored by older versions. The network this Mac has let the other side
     * into: its id, as base64url. Only once it has.
     */
    val net: String? = null,
    /** The public key by which this device is known in networks: SubjectPublicKeyInfo as base64url. */
    val netKey: String? = null,
    /** Where this Mac takes connections of protocol 2. */
    val netPort: Int? = null,
    /** The user paused syncing on that device: it takes no clips for now. Null from versions before 0.4. */
    val paused: Boolean? = null,
    val platform: Platform = Platform.OTHER,
    val protocolVersion: Int = SynclikoProtocol.VERSION,
) {
    fun supports(feature: String) = features?.contains(feature) == true
}

/** Names in [Hello.features]. */
object Feature {
    /** Takes files (PROTOCOL.md §7). */
    const val FILES = "files"
}

@Serializable
data class PairRequest(
    val deviceId: String,
    val deviceName: String,
    val platform: Platform = Platform.OTHER,
    val token: String,
)

@Serializable
data class PairResult(
    val accepted: Boolean,
    val deviceId: String,
    val deviceName: String,
    val reason: String? = null,
)

@Serializable
enum class ClipKind {
    @SerialName("text") TEXT,
    @SerialName("url") URL,
    @SerialName("image") IMAGE,
}

@Serializable
data class ClipHeader(
    val createdAt: Long,
    val id: String,
    val kind: ClipKind,
    val mime: String,
    val origin: String,
    val sensitive: Boolean,
    val sha256: String,
    val size: Int,
)

@Serializable
data class ClipChunk(val id: String, val offset: Int)

@Serializable
data class Ack(val id: String)

@Serializable
data class Ping(val t: Long)

@Serializable
data class Endpoint(
    val host: String,
    /** A kind this version doesn't know is still an address worth trying: it decodes as LAN. */
    val kind: Kind = Kind.LAN,
    val port: Int,
) {
    @Serializable
    enum class Kind {
        @SerialName("lan") LAN,
        @SerialName("tailscale") TAILSCALE,
        @SerialName("bonjour") BONJOUR,
    }
}

@Serializable
data class Endpoints(val endpoints: List<Endpoint>)

@Serializable
data class ProtocolError(
    /** Unknown codes from newer versions decode as BAD_FRAME, so the message still gets through. */
    val code: Code = Code.BAD_FRAME,
    val message: String,
) {
    @Serializable
    enum class Code {
        @SerialName("version") VERSION,
        @SerialName("unauthorized") UNAUTHORIZED,
        @SerialName("badFrame") BAD_FRAME,
        @SerialName("unknownType") UNKNOWN_TYPE,
        @SerialName("tooLarge") TOO_LARGE,
        @SerialName("hashMismatch") HASH_MISMATCH,
        @SerialName("pairingClosed") PAIRING_CLOSED,
        @SerialName("badToken") BAD_TOKEN,
        @SerialName("rejected") REJECTED,
    }
}

/** "I have a file for you." Offered again with the same id after a reconnect. */
@Serializable
data class FileOffer(
    val id: String,
    val mime: String,
    val name: String,
    /** Unknown for some sources. */
    val size: Long? = null,
)

/** A place in a file. As fileAccept and fileProgress: the bytes the receiver has; as fileChunk: where the payload goes. */
@Serializable
data class FilePosition(val id: String, val offset: Long)

@Serializable
data class FileEnd(
    val id: String,
    /** Of the whole file, however many connections it took. */
    val sha256: String,
    val size: Long,
)

@Serializable
data class FileDone(val id: String)

@Serializable
data class FileCancel(
    val id: String,
    /** Unknown reasons from newer versions decode as FAILED: the transfer ends all the same. */
    val reason: Reason = Reason.FAILED,
) {
    @Serializable
    enum class Reason {
        @SerialName("cancelled") CANCELLED,
        @SerialName("noSpace") NO_SPACE,
        @SerialName("failed") FAILED,
    }
}

@Serializable
internal class EmptyHeader

/** A decoded, typed protocol message. */
sealed interface Message {
    val type: FrameType

    data class HelloMsg(val hello: Hello) : Message { override val type get() = FrameType.HELLO }
    data class PairRequestMsg(val request: PairRequest) : Message { override val type get() = FrameType.PAIR_REQUEST }
    data class PairResultMsg(val result: PairResult) : Message { override val type get() = FrameType.PAIR_RESULT }
    class ClipMsg(val header: ClipHeader, val data: ByteArray) : Message {
        override val type get() = FrameType.CLIP
        override fun equals(other: Any?) = other is ClipMsg && header == other.header && data.contentEquals(other.data)
        override fun hashCode() = header.hashCode() * 31 + data.contentHashCode()
    }
    class ClipChunkMsg(val chunk: ClipChunk, val data: ByteArray) : Message {
        override val type get() = FrameType.CLIP_CHUNK
        override fun equals(other: Any?) = other is ClipChunkMsg && chunk == other.chunk && data.contentEquals(other.data)
        override fun hashCode() = chunk.hashCode() * 31 + data.contentHashCode()
    }
    data class AckMsg(val ack: Ack) : Message { override val type get() = FrameType.ACK }
    data class PingMsg(val ping: Ping) : Message { override val type get() = FrameType.PING }
    data class PongMsg(val ping: Ping) : Message { override val type get() = FrameType.PONG }
    data object RequestLatest : Message { override val type get() = FrameType.REQUEST_LATEST }
    data class EndpointsMsg(val endpoints: Endpoints) : Message { override val type get() = FrameType.ENDPOINTS }
    data class FileOfferMsg(val offer: FileOffer) : Message { override val type get() = FrameType.FILE_OFFER }
    data class FileAcceptMsg(val position: FilePosition) : Message { override val type get() = FrameType.FILE_ACCEPT }
    class FileChunkMsg(val position: FilePosition, val data: ByteArray) : Message {
        override val type get() = FrameType.FILE_CHUNK
        override fun equals(other: Any?) = other is FileChunkMsg && position == other.position && data.contentEquals(other.data)
        override fun hashCode() = position.hashCode() * 31 + data.contentHashCode()
    }
    data class FileEndMsg(val end: FileEnd) : Message { override val type get() = FrameType.FILE_END }
    data class FileProgressMsg(val position: FilePosition) : Message { override val type get() = FrameType.FILE_PROGRESS }
    data class FileDoneMsg(val done: FileDone) : Message { override val type get() = FrameType.FILE_DONE }
    data class FileCancelMsg(val cancel: FileCancel) : Message { override val type get() = FrameType.FILE_CANCEL }
    data class ErrorMsg(val error: ProtocolError) : Message { override val type get() = FrameType.ERROR }
}

class UnknownFrameTypeException(val rawType: Int) : Exception("unknown frame type 0x${rawType.toString(16)}")
class BadHeaderException(type: FrameType, cause: Throwable) : Exception("bad $type header", cause)

object SynclikoProtocol {
    const val VERSION = 1
    const val DEFAULT_PORT = 47823
    const val BONJOUR_TYPE = "_syncliko._tcp"
    const val ALPN = "syncliko/1"
    const val CHUNK_SIZE = 262_144
    const val MAX_CLIP_SIZE = 20 * 1_048_576
    /**
     * How far a sender of a file may run ahead of what the receiver has written: the most that a clip or a pong may
     * have to wait behind.
     */
    const val FILE_WINDOW = 2 * 1_048_576
    const val LATEST_MAX_AGE_MS = 120_000L
    const val PING_INTERVAL_MS = 45_000L
    const val IDLE_TIMEOUT_MS = 120_000L

    val json = Json {
        ignoreUnknownKeys = true
        explicitNulls = false
        coerceInputValues = true // unknown enum values fall back to the default, where a property has one
        encodeDefaults = true
    }

    private fun <T> h(serializer: KSerializer<T>, value: T) = json.encodeToString(serializer, value).encodeToByteArray()

    fun encode(message: Message): Frame {
        val t = message.type.code
        return when (message) {
            is Message.HelloMsg -> Frame(t, h(Hello.serializer(), message.hello))
            is Message.PairRequestMsg -> Frame(t, h(PairRequest.serializer(), message.request))
            is Message.PairResultMsg -> Frame(t, h(PairResult.serializer(), message.result))
            is Message.ClipMsg -> Frame(t, h(ClipHeader.serializer(), message.header), message.data)
            is Message.ClipChunkMsg -> Frame(t, h(ClipChunk.serializer(), message.chunk), message.data)
            is Message.AckMsg -> Frame(t, h(Ack.serializer(), message.ack))
            is Message.PingMsg -> Frame(t, h(Ping.serializer(), message.ping))
            is Message.PongMsg -> Frame(t, h(Ping.serializer(), message.ping))
            Message.RequestLatest -> Frame(t, h(EmptyHeader.serializer(), EmptyHeader()))
            is Message.EndpointsMsg -> Frame(t, h(Endpoints.serializer(), message.endpoints))
            is Message.FileOfferMsg -> Frame(t, h(FileOffer.serializer(), message.offer))
            is Message.FileAcceptMsg -> Frame(t, h(FilePosition.serializer(), message.position))
            is Message.FileChunkMsg -> Frame(t, h(FilePosition.serializer(), message.position), message.data)
            is Message.FileEndMsg -> Frame(t, h(FileEnd.serializer(), message.end))
            is Message.FileProgressMsg -> Frame(t, h(FilePosition.serializer(), message.position))
            is Message.FileDoneMsg -> Frame(t, h(FileDone.serializer(), message.done))
            is Message.FileCancelMsg -> Frame(t, h(FileCancel.serializer(), message.cancel))
            is Message.ErrorMsg -> Frame(t, h(ProtocolError.serializer(), message.error))
        }
    }

    fun decode(frame: Frame): Message {
        val type = frame.type ?: throw UnknownFrameTypeException(frame.rawType)
        fun <T> d(serializer: KSerializer<T>): T =
            try {
                json.decodeFromString(serializer, frame.header.decodeToString())
            } catch (e: Exception) {
                throw BadHeaderException(type, e)
            }
        return when (type) {
            FrameType.HELLO -> Message.HelloMsg(d(Hello.serializer()))
            FrameType.PAIR_REQUEST -> Message.PairRequestMsg(d(PairRequest.serializer()))
            FrameType.PAIR_RESULT -> Message.PairResultMsg(d(PairResult.serializer()))
            FrameType.CLIP -> Message.ClipMsg(d(ClipHeader.serializer()), frame.payload)
            FrameType.CLIP_CHUNK -> Message.ClipChunkMsg(d(ClipChunk.serializer()), frame.payload)
            FrameType.ACK -> Message.AckMsg(d(Ack.serializer()))
            FrameType.PING -> Message.PingMsg(d(Ping.serializer()))
            FrameType.PONG -> Message.PongMsg(d(Ping.serializer()))
            FrameType.REQUEST_LATEST -> Message.RequestLatest
            FrameType.ENDPOINTS -> Message.EndpointsMsg(d(Endpoints.serializer()))
            FrameType.FILE_OFFER -> Message.FileOfferMsg(d(FileOffer.serializer()))
            FrameType.FILE_ACCEPT -> Message.FileAcceptMsg(d(FilePosition.serializer()))
            FrameType.FILE_CHUNK -> Message.FileChunkMsg(d(FilePosition.serializer()), frame.payload)
            FrameType.FILE_END -> Message.FileEndMsg(d(FileEnd.serializer()))
            FrameType.FILE_PROGRESS -> Message.FileProgressMsg(d(FilePosition.serializer()))
            FrameType.FILE_DONE -> Message.FileDoneMsg(d(FileDone.serializer()))
            FrameType.FILE_CANCEL -> Message.FileCancelMsg(d(FileCancel.serializer()))
            FrameType.ERROR -> Message.ErrorMsg(d(ProtocolError.serializer()))
        }
    }
}
