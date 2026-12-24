package com.syncliko.android.sync

import android.content.Context
import com.syncliko.android.R
import com.syncliko.android.core.PairedMac
import com.syncliko.protocol.Feature
import com.syncliko.transport.SyncClient

/** Why connecting to a Mac fails, when it's something the user can fix by pairing with it again. */
enum class ConnectionProblem { NONE, MAC_FORGOT_PHONE, MAC_IDENTITY_CHANGED, PHONE_KEY_REPLACED }

/** One paired Mac as the app shows it. */
data class MacState(
    val mac: PairedMac,
    /** Its name, told apart from another Mac with the same one. */
    val label: String = mac.name,
    val connection: SyncClient.State = SyncClient.State.Idle,
    val problem: ConnectionProblem = if (mac.needsPairing) ConnectionProblem.PHONE_KEY_REPLACED else ConnectionProblem.NONE,
) {
    val id: String get() = mac.id
    val isConnected: Boolean get() = connection is SyncClient.State.Connected
}

enum class MacStatus { CONNECTED, PAUSED_THERE, CONNECTING, AWAY, NEEDS_PAIRING, OFF }

/**
 * The client alternates between trying and waiting while the Mac is away. That's one state for the user: only the first
 * attempt shows as connecting, or the card would flip every second.
 */
val MacState.status: MacStatus
    get() {
        val state = connection
        return when {
            !mac.enabled -> MacStatus.OFF
            state is SyncClient.State.Connected -> if (state.peer.paused == true) MacStatus.PAUSED_THERE else MacStatus.CONNECTED
            problem != ConnectionProblem.NONE -> MacStatus.NEEDS_PAIRING
            state is SyncClient.State.Waiting || (state is SyncClient.State.Connecting && state.attempt > 1) -> MacStatus.AWAY
            else -> MacStatus.CONNECTING
        }
    }

/** Its Syncliko is from before files (0.5). Only a connected Mac tells. */
val MacState.takesNoFiles: Boolean get() = (connection as? SyncClient.State.Connected)?.peer?.supports(Feature.FILES) == false

/** What the status card, the notification and the tile say about all Macs together. */
enum class SyncStatus { CONNECTED, PAUSED, PAUSED_ON_MAC, CONNECTING, OFFLINE, NEEDS_PAIRING, PHONE_KEY_BROKEN, ALL_OFF }

/**
 * One working Mac is enough to be connected: that another one is at the office is no reason to worry. A problem comes up here
 * only when nothing is connected, and not while a Mac without one may still answer.
 */
fun overallStatus(macs: List<MacState>, paused: Boolean, phoneKeyBroken: Boolean): SyncStatus {
    val statuses = macs.map { it.status }
    return when {
        paused -> SyncStatus.PAUSED
        statuses.all { it == MacStatus.OFF } -> SyncStatus.ALL_OFF
        MacStatus.CONNECTED in statuses -> SyncStatus.CONNECTED
        MacStatus.PAUSED_THERE in statuses -> SyncStatus.PAUSED_ON_MAC
        phoneKeyBroken -> SyncStatus.PHONE_KEY_BROKEN
        MacStatus.CONNECTING in statuses -> SyncStatus.CONNECTING
        MacStatus.NEEDS_PAIRING in statuses -> SyncStatus.NEEDS_PAIRING
        else -> SyncStatus.OFFLINE
    }
}

/** Of several Macs with the same name, all but the one paired first get a number. */
fun uniqueNames(names: List<String>): List<String> = names.fold(emptyList()) { taken, name ->
    taken + if (name !in taken) name else generateSequence(2) { it + 1 }.map { "$name ($it)" }.first { it !in taken && it !in names }
}

/**
 * The Macs whose problem gets a notification of its own. The status notification tells about it only if there is one, and
 * nothing is connected. An alert that is [shown] stays until its problem is solved, whatever the other Macs do meanwhile.
 */
fun alertedMacs(macs: List<MacState>, hasStatusNotification: Boolean, shown: Set<String>): Set<String> = macs.filter { state ->
    when {
        state.status != MacStatus.NEEDS_PAIRING -> false
        // It happened while the user was pairing another Mac, and the app said so right there.
        state.problem == ConnectionProblem.PHONE_KEY_REPLACED -> false
        !hasStatusNotification -> true
        else -> macs.any { it.isConnected } || (state.id in shown && macs.size > 1)
    }
}.mapTo(LinkedHashSet()) { it.id }

enum class SendResult { SENT, QUEUED, NOTHING, UNSUPPORTED, DUPLICATE, PAUSED, PAUSED_ON_MAC, TOO_LARGE, NOT_PAIRED, ALL_OFF }

/** What became of something the user sent. [fates] has every switched-on Mac by its label, if it got that far. */
data class SendReport(val result: SendResult, val fates: Map<String, Fate> = emptyMap()) {
    fun macs(fate: Fate): List<String> = fates.filterValues { it == fate }.keys.toList()

    companion object {
        /** One Mac that got it makes it "sent". It's a duplicate only if every Mac has it already. */
        fun of(fates: Map<String, Fate>) = SendReport(
            when {
                Fate.SENT in fates.values -> SendResult.SENT
                Fate.WAITING in fates.values -> SendResult.QUEUED
                Fate.PAUSED in fates.values -> SendResult.PAUSED_ON_MAC
                else -> SendResult.DUPLICATE
            },
            fates,
        )
    }
}

/** "MacBook Pro", or "2 Macs". */
fun macNames(context: Context, labels: List<String>): String =
    labels.singleOrNull() ?: context.resources.getQuantityString(R.plurals.macs, labels.size, labels.size)
