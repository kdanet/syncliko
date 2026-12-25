package com.syncliko.android.core

import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.base64UrlDecode
import com.syncliko.protocol.base64UrlEncode
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray

/** A Mac with Syncliko 0.5 or older that this phone is paired with, as it's remembered between starts. Everybody else is a [NetDevice]. */
data class PairedMac(
    val target: MacTarget,
    /** Switched off, it's not connected and gets no copies. */
    val enabled: Boolean = true,
    /** When the clipboard content that last reached this Mac was copied (ClipDescription.getTimestamp). */
    val handledCopyAt: Long = 0,
    /** The one-time token of the pairing link used last. */
    val usedInvite: String? = null,
    /** This phone had to make a new key after they were paired. The Mac doesn't know that one. */
    val needsPairing: Boolean = false,
    /** Its key in the network it has let this phone into (0.6). Once it's connected there, this entry has done its job. */
    val netKey: String? = null,
) {
    val id: String get() = target.deviceId
    val name: String get() = target.name
}

/**
 * The Macs after pairing with [target]. One we know keeps its place and gets the new key; another one is added, or takes
 * the place of [replacing].
 *
 * @param unpairedCopyAt the newest [PairedMac.handledCopyAt] of the Macs that were unpaired.
 */
fun List<PairedMac>.paired(target: MacTarget, usedInvite: String, replacing: String?, unpairedCopyAt: Long): List<PairedMac> {
    // What was copied before belongs to the Macs paired by then: a new one doesn't get it when the app is opened.
    val handledCopyAt = firstOrNull { it.id == target.deviceId }?.handledCopyAt ?: maxOf(maxOfOrNull { it.handledCopyAt } ?: 0, unpairedCopyAt)
    val mac = PairedMac(target, handledCopyAt = handledCopyAt, usedInvite = usedInvite)
    val place = indexOfFirst { it.id == mac.id }.takeIf { it >= 0 } ?: indexOfFirst { it.id == replacing }
    return if (place < 0) this + mac else mapIndexed { index, old -> if (index == place) mac else old }
}

/** The paired Macs as text for the preferences. */
object SavedMacs {
    private val json = Json { ignoreUnknownKeys = true }

    @Serializable
    private data class SavedEndpoint(val host: String, val port: Int, val kind: String)

    /** The first four fields are all there was until 0.4, for the only Mac. */
    @Serializable
    private data class SavedMac(
        val deviceId: String,
        val name: String,
        val fingerprint: String,
        val endpoints: List<SavedEndpoint>,
        val enabled: Boolean = true,
        val handledCopyAt: Long = 0,
        val usedInvite: String? = null,
        val needsPairing: Boolean = false,
        val netKey: String? = null,
    )

    fun encode(macs: List<PairedMac>): String = json.encodeToString(macs.map { mac ->
        SavedMac(
            mac.id,
            mac.name,
            base64UrlEncode(mac.target.fingerprint),
            mac.target.endpoints.map { SavedEndpoint(it.host, it.port, it.kind.name) },
            mac.enabled,
            mac.handledCopyAt,
            mac.usedInvite,
            mac.needsPairing,
            mac.netKey,
        )
    })

    /** One by one: an entry that can't be read doesn't take the others along. */
    fun decode(raw: String): List<PairedMac> = runCatching { json.parseToJsonElement(raw).jsonArray }.getOrDefault(emptyList())
        .mapNotNull { entry -> runCatching { json.decodeFromJsonElement(SavedMac.serializer(), entry).restore() }.getOrNull() }

    /** The only Mac of 0.4 and before. What's per Mac now was saved next to it. */
    fun migrate(mac: String, handledCopyAt: Long, usedInvite: String?): List<PairedMac> =
        decode("[$mac]").map { it.copy(handledCopyAt = handledCopyAt, usedInvite = usedInvite) }

    private fun SavedMac.restore(): PairedMac? {
        val target = MacTarget(
            deviceId,
            name,
            base64UrlDecode(fingerprint) ?: return null,
            endpoints.map { e -> HostPort(e.host, e.port, Endpoint.Kind.entries.firstOrNull { it.name == e.kind } ?: Endpoint.Kind.LAN) },
        )
        return PairedMac(target, enabled, handledCopyAt, usedInvite, needsPairing, netKey)
    }
}
