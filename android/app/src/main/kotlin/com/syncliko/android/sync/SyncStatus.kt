package com.syncliko.android.sync

import android.content.Context
import com.syncliko.android.R
import com.syncliko.android.core.NetDevice
import com.syncliko.android.core.PairedMac
import com.syncliko.network.Endpoint as NetEndpoint
import com.syncliko.network.Id
import com.syncliko.network.Link
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Feature
import com.syncliko.protocol.Hello
import com.syncliko.protocol.base64UrlDecode
import com.syncliko.transport.SyncClient

/** Why connecting to a device fails, when it's something the user can fix by pairing with it again. */
enum class ConnectionProblem { NONE, FORGOT_PHONE, IDENTITY_CHANGED, PHONE_KEY_REPLACED }

/** One Mac that this phone is still connected to the old way, by protocol 1. */
data class MacState(
    val mac: PairedMac,
    val connection: SyncClient.State = SyncClient.State.Idle,
    val problem: ConnectionProblem = if (mac.needsPairing) ConnectionProblem.PHONE_KEY_REPLACED else ConnectionProblem.NONE,
) {
    val id: String get() = mac.id

    /** It speaks for a network from which it was removed, as [removed] knows ([com.syncliko.network.Status.removed]). Removed is removed, here, too. */
    fun isRemoved(removed: Map<Id, Set<Id>>): Boolean =
        (connection as? SyncClient.State.Connected)?.peer?.promise()?.let { it.key in removed[it.net].orEmpty() } == true
}

/** Where a Mac with 0.6 or newer waits for this phone, once it has let it into its network. */
class Promise(val key: Id, val net: Id, val port: Int)

/** Null from a Mac that hasn't, or doesn't know of networks. */
fun Hello.promise(): Promise? {
    val spki = netKey?.let(::base64UrlDecode) ?: return null
    return Promise(Id.ofKey(spki), Id.parse(net) ?: return null, netPort?.takeIf { it in 1..65535 } ?: return null)
}

/** One device in a network with this phone. */
data class NetState(
    val device: NetDevice,
    val link: Link = Link.AWAY,
    /** When it was last connected, 0 if never. */
    val seen: Long = 0,
    /** It knows about every device added and removed. */
    val informed: Boolean = false,
    val endpoints: List<NetEndpoint> = emptyList(),
) {
    val id: String get() = device.id
    /** Connected and taking part, so it passes copies on to the others. */
    val isRelay: Boolean get() = (link == Link.CONNECTED || link == Link.OVERLAY) && !device.limited && !device.off
}

enum class DeviceStatus {
    CONNECTED, PAUSED_THERE, CONNECTING,
    /** Not connected itself, but another device is that passes copies on. Whether it's there nobody here can tell. */
    INDIRECT,
    AWAY, NEEDS_PAIRING, OFF,
}

/** One of the user's devices as the app shows it, whichever protocol it speaks. */
data class DeviceState(
    val id: String,
    /** Its name, told apart from another device with the same one. */
    val label: String,
    val status: DeviceStatus,
    val os: String = "macos",
    val problem: ConnectionProblem = ConnectionProblem.NONE,
    /** Connected through Tailscale or the like. */
    val isRemote: Boolean = false,
    /** Which device passes copies on to it ([DeviceStatus.INDIRECT]). An id, and once the list is complete the label. */
    val through: String? = null,
    /** An attempt to connect is running. */
    val isTrying: Boolean = false,
    /** Its Syncliko is from before files (0.5). Only a connected device tells. */
    val takesNoFiles: Boolean = false,
    /** While it's paused, files for it wait here. */
    val holdsFiles: Boolean = false,
    val addresses: List<String> = emptyList(),
    /** Null for a Mac that is still connected the old way. */
    val net: NetState? = null,
) {
    val isConnected: Boolean get() = status == DeviceStatus.CONNECTED || status == DeviceStatus.PAUSED_THERE
    val enabled: Boolean get() = status != DeviceStatus.OFF
    /** Copies don't go there by themselves. */
    val limited: Boolean get() = net?.device?.limited == true
    val isPhone: Boolean get() = net?.device?.isPhone == true
}

/**
 * The client alternates between trying and waiting while the Mac is away. That's one state for the user: only the first
 * attempt shows as connecting, or the card would flip every second.
 */
fun MacState.device(): DeviceState {
    val state = connection
    val connected = state as? SyncClient.State.Connected
    return DeviceState(
        id, mac.name,
        when {
            !mac.enabled -> DeviceStatus.OFF
            connected != null -> if (connected.peer.paused == true) DeviceStatus.PAUSED_THERE else DeviceStatus.CONNECTED
            problem != ConnectionProblem.NONE -> DeviceStatus.NEEDS_PAIRING
            state is SyncClient.State.Waiting || (state is SyncClient.State.Connecting && state.attempt > 1) -> DeviceStatus.AWAY
            else -> DeviceStatus.CONNECTING
        },
        problem = problem,
        isRemote = connected?.endpoint?.kind == Endpoint.Kind.TAILSCALE,
        isTrying = state is SyncClient.State.Connecting,
        takesNoFiles = connected?.peer?.supports(Feature.FILES) == false,
        holdsFiles = connected?.peer?.paused == true,
        addresses = mac.target.endpoints.map { "${it.host}:${it.port}" },
    )
}

/** @param isSearching the phone has just begun to look for its devices, so none of them counts as away yet. */
fun List<NetState>.devices(isSearching: Boolean): List<DeviceState> = map { state ->
    val device = state.device
    val relay = firstOrNull { it !== state && it.isRelay && it.device.nets.any { net -> net in device.nets } }
    val status = when {
        device.lost != null -> DeviceStatus.NEEDS_PAIRING
        device.off -> DeviceStatus.OFF
        state.link == Link.PAUSED -> DeviceStatus.PAUSED_THERE
        state.link != Link.AWAY -> DeviceStatus.CONNECTED
        // What's for a server alone isn't passed on by others.
        relay != null && !device.limited -> DeviceStatus.INDIRECT
        isSearching && !device.isPhone -> DeviceStatus.CONNECTING
        else -> DeviceStatus.AWAY
    }
    DeviceState(
        device.id, device.name, status, device.os,
        problem = when (device.lost) {
            null -> ConnectionProblem.NONE
            NetDevice.Lost.REMOVED -> ConnectionProblem.FORGOT_PHONE
            NetDevice.Lost.NEW_KEY -> ConnectionProblem.PHONE_KEY_REPLACED
        },
        isRemote = state.link == Link.OVERLAY,
        through = relay?.id.takeIf { status == DeviceStatus.INDIRECT },
        isTrying = isSearching && status == DeviceStatus.CONNECTING,
        holdsFiles = state.link == Link.PAUSED,
        addresses = state.endpoints.map { "${it.host}:${it.port}" },
        net = state,
    )
}

/**
 * All devices in one list. A Mac that is just moving to its network is in both; it stays the old one until it's connected there,
 * unless it has closed the old way already.
 */
fun allDevices(macs: List<MacState>, net: List<NetState>, isSearching: Boolean): List<DeviceState> {
    val members = net.filter { it.device.lost == null }.map { it.id }
    val old = macs.filterNot { it.problem == ConnectionProblem.FORGOT_PHONE && it.mac.netKey in members }
    val moving = old.mapNotNull { it.mac.netKey }
    val all = old.map { it.device() } + net.devices(isSearching).filter { it.id !in moving }
    val labelled = all.zip(uniqueNames(all.map { it.label })) { device, label -> device.copy(label = label) }
    val names = labelled.associate { it.id to it.label } + net.filter { it.id in moving }.associate { it.id to it.device.name }
    return labelled.map { if (it.through == null) it else it.copy(through = names[it.through]) }
}

/** Whatever the device [lost] has brought in, also through others that it had added. Whoever has it now may have done that. */
fun suspects(lost: String, devices: List<DeviceState>): Set<String> {
    val found = mutableSetOf(lost)
    while (found.addAll(devices.filter { it.net?.device?.adder in found }.map { it.id })) continue
    return found - lost
}

/** What the status card, the notification and the tile say about all devices together. */
enum class SyncStatus { CONNECTED, PAUSED, PAUSED_THERE, CONNECTING, OFFLINE, NEEDS_PAIRING, PHONE_KEY_BROKEN, ALL_OFF }

/**
 * One working device is enough to be connected: that another one is at the office is no reason to worry. A problem comes up here
 * only when nothing is connected, and not while a device without one may still answer. Servers don't count next to others: what's
 * copied doesn't go there.
 */
fun overallStatus(devices: List<DeviceState>, paused: Boolean, phoneKeyBroken: Boolean): SyncStatus {
    val statuses = devices.filterNot { it.limited }.ifEmpty { devices }.map { it.status }
    return when {
        paused -> SyncStatus.PAUSED
        statuses.all { it == DeviceStatus.OFF } -> SyncStatus.ALL_OFF
        DeviceStatus.CONNECTED in statuses -> SyncStatus.CONNECTED
        DeviceStatus.PAUSED_THERE in statuses -> SyncStatus.PAUSED_THERE
        phoneKeyBroken -> SyncStatus.PHONE_KEY_BROKEN
        DeviceStatus.CONNECTING in statuses -> SyncStatus.CONNECTING
        DeviceStatus.NEEDS_PAIRING in statuses -> SyncStatus.NEEDS_PAIRING
        else -> SyncStatus.OFFLINE
    }
}

/** Of several devices with the same name, all but the one paired first get a number. */
fun uniqueNames(names: List<String>): List<String> = names.fold(emptyList()) { taken, name ->
    taken + if (name !in taken) name else generateSequence(2) { it + 1 }.map { "$name ($it)" }.first { it !in taken && it !in names }
}

/**
 * The devices whose problem gets a notification of its own. The status notification tells about it only if there is one, and
 * nothing is connected. An alert that is [shown] stays until its problem is solved, whatever the others do meanwhile.
 */
fun alertedDevices(devices: List<DeviceState>, hasStatusNotification: Boolean, shown: Set<String>): Set<String> = devices.filter { state ->
    when {
        state.status != DeviceStatus.NEEDS_PAIRING -> false
        // It happened while the user was pairing another device, and the app said so right there.
        state.problem == ConnectionProblem.PHONE_KEY_REPLACED -> false
        !hasStatusNotification -> true
        else -> devices.any { it.isConnected } || (state.id in shown && devices.size > 1)
    }
}.mapTo(LinkedHashSet()) { it.id }

enum class SendResult { SENT, QUEUED, NOTHING, UNSUPPORTED, DUPLICATE, PAUSED, PAUSED_THERE, TOO_LARGE, NOT_PAIRED, ALL_OFF, /** To a server, for which nothing waits. */ OFFLINE }

/** What became of something the user sent. [fates] has the switched-on devices by their labels, if it got that far. */
data class SendReport(val result: SendResult, val fates: Map<String, Fate> = emptyMap()) {
    fun devices(fate: Fate): List<String> = fates.filterValues { it == fate }.keys.toList()

    companion object {
        /** One device that got it makes it "sent". It's a duplicate only if every one has it already. */
        fun of(fates: Map<String, Fate>) = SendReport(
            when {
                Fate.SENT in fates.values -> SendResult.SENT
                Fate.WAITING in fates.values -> SendResult.QUEUED
                Fate.PAUSED in fates.values -> SendResult.PAUSED_THERE
                else -> SendResult.DUPLICATE
            },
            fates,
        )
    }
}

/** "MacBook Pro", or "2 devices". */
fun deviceNames(context: Context, labels: List<String>): String =
    labels.singleOrNull() ?: context.resources.getQuantityString(R.plurals.devices, labels.size, labels.size)

/**
 * What becomes of a copy that has been handed to the node, for each device it's meant for. One that gets it only through another
 * device isn't mentioned while that one is there: nobody here will know whether it did.
 */
fun List<DeviceState>.netFates(): Map<DeviceState, Fate> = filter { it.net != null && it.enabled && !it.limited && it.status != DeviceStatus.NEEDS_PAIRING }
    .mapNotNull { device ->
        when (device.status) {
            DeviceStatus.CONNECTED -> device to Fate.SENT
            DeviceStatus.PAUSED_THERE -> device to Fate.PAUSED
            DeviceStatus.INDIRECT -> null
            // Phones get it through a computer, so it's that one the user has to wait for.
            else -> if (device.isPhone && any { it.net != null && it.enabled && !it.isPhone && !it.limited }) null else device to Fate.WAITING
        }
    }.toMap()
