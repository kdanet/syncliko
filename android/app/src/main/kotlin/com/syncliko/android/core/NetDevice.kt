package com.syncliko.android.core

import com.syncliko.network.Status
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray

/**
 * A device this phone shares a network with, as the app remembers it. The node knows more, but it can tell only once the phone's
 * key is there, and that can take a while after a start.
 */
@Serializable
data class NetDevice(
    /** Its key. */
    val id: String,
    val name: String,
    val os: String,
    /** Gets only what is sent to it: a server. */
    val limited: Boolean = false,
    /** Who added it: the name, and the key. */
    val addedBy: String? = null,
    val adder: String? = null,
    /** Switched off here. */
    val off: Boolean = false,
    val nets: List<String> = emptyList(),
    /** This phone isn't in its network any more. */
    val lost: Lost? = null,
) {
    /** Nobody can call a phone, so it's never connected to this one directly. */
    val isPhone: Boolean get() = os == "android" || os == "ios"

    enum class Lost { REMOVED, NEW_KEY }

    companion object {
        private val json = Json { ignoreUnknownKeys = true }

        fun encode(devices: List<NetDevice>): String = json.encodeToString(devices)

        /** One by one: an entry that can't be read doesn't take the others along. */
        fun decode(raw: String): List<NetDevice> = runCatching { json.parseToJsonElement(raw).jsonArray }.getOrDefault(emptyList())
            .mapNotNull { entry -> runCatching { json.decodeFromJsonElement(serializer(), entry) }.getOrNull() }
    }
}

/** What has to survive a start besides the node's own state. */
interface NetworkMemory {
    var devices: List<NetDevice>
    /** The key of this phone that [devices] know. */
    var ownKey: String?
    /** When the clipboard content that last reached one of them was copied. */
    var copyAt: Long
}

fun com.syncliko.network.Device.remembered() = NetDevice("$key", name, os, limited, addedBy, adder?.toString(), off, nets.map { "$it" })

/**
 * The devices after the node has spoken. Those we know keep their place.
 *
 * If this phone is out of a network, its computers stay in the list as [why] lost: pairing with one of them brings back the rest.
 * Not if the user has [left] the network here.
 */
fun List<NetDevice>.updated(status: Status, left: Set<String>, why: NetDevice.Lost): List<NetDevice> {
    val now = status.devices.associate { "${it.key}" to it.remembered() }
    val nets = status.nets.map { "$it" }
    val kept = mapNotNull { old ->
        now[old.id] ?: when {
            old.lost != null -> old
            old.nets.any { it in nets } || left.containsAll(old.nets) -> null
            else -> old.copy(lost = why).takeUnless { it.isPhone || it.limited }
        }
    }
    return kept + now.values.filter { new -> kept.none { it.id == new.id } }
}
