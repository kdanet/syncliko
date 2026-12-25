package com.syncliko.network

import kotlinx.serialization.Serializable

/**
 * Where the app keeps what a device remembers besides its key: networks, addresses, stamps. One text, a few KB for a handful of
 * devices, that only this app may read. Called on a background thread.
 */
interface Storage {
    /** Null if nothing was ever saved. Throws if it can't be read: an empty start would mean pairing everything again. */
    fun load(): String?
    /** Replaces everything at once, or throws and leaves the old state. */
    fun save(state: String)
}

/** What we know about a device besides the statements. */
@Serializable
internal data class Known(
    val name: String = "",
    val os: String = "",
    val endpoints: List<Endpoint> = emptyList(),
    /** When it was last connected, by the wall clock. */
    val seen: Long = 0,
    /** Nothing goes there or comes from there. */
    val off: Boolean = false,
    /** A network it let us into, while its statements don't show it yet: the connection broke right after pairing. */
    val promised: String? = null,
)

/** The same fields as state.json of the reference implementation. */
@Serializable
internal data class Saved(
    val highest: Long = 0,
    val paused: Boolean = false,
    val networks: List<SavedNetwork> = emptyList(),
    val devices: Map<String, Known> = emptyMap(),
) {
    fun text() = Message.json.encodeToString(serializer(), this)

    fun readNetworks(): List<Network> {
        val full = networks.mapNotNull { n ->
            Network.unknown(Id.parse(n.id) ?: return@mapNotNull null).apply {
                take(n.statements.mapNotNull { (bytes, signature) -> Statement.parse(unb64(bytes) ?: return@mapNotNull null, unb64(signature) ?: return@mapNotNull null) })
            }.takeIf { it.size > 0 }
        }
        val promised = devices.values.mapNotNull { Id.parse(it.promised) }.distinct().filter { id -> full.none { it.id == id } }
        return full + promised.map(Network::unknown)
    }

    companion object {
        fun parse(text: String?) = if (text == null) Saved() else Message.json.decodeFromString(serializer(), text)
    }
}

/** Each statement is its bytes and its signature. */
@Serializable
internal data class SavedNetwork(val id: String, val statements: List<List<String>>) {
    constructor(n: Network) : this(n.id.toString(), n.statements.map { listOf(b64(it.bytes), b64(it.signature)) })
}
