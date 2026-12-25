package com.syncliko.android.sync

import com.syncliko.protocol.Clip
import com.syncliko.protocol.SynclikoProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/** Content that was just sent or received and comes back this fast is an echo. Later it's a new copy of the same thing. */
internal const val ECHO_MS = 15_000L

/**
 * What one Mac still has to get from this phone, and what it has. All devices of the networks have one together: the node knows
 * them one by one. Not thread-safe: the controller runs every call on one
 * thread. Only [hasCopy], [lastSent] and [isPausedThere] may be asked from anywhere.
 */
class Outbox(
    val macId: String,
    handledCopyAt: Long,
    private val clock: () -> Long,
    /** Hands a clip to the connection. False if there is none, or syncing is paused on the Mac. */
    private val transmit: (Clip) -> Boolean,
    private val pausedThere: () -> Boolean,
    /** [handledCopyAt] changed: remember it for the next start. */
    private val onHandled: (Long) -> Unit,
    /** Whoever [transmit] hands a clip to keeps it as long as it's fresh and delivers it by itself: the node does. */
    private val isKept: Boolean = false,
) {
    private inner class Queued(val clip: Clip, val copiedAt: Long) {
        private val since = clock()
        /** By how long it has been waiting, not by when it was copied: the user may well send an old copy now. */
        val isFresh: Boolean get() = clock() - since <= SynclikoProtocol.LATEST_MAX_AGE_MS
    }

    private class Known(val hash: String, val at: Long, val arrived: Boolean)

    /** Copied while the Mac was away, or not acknowledged. Sent as soon as it's back, if it's still fresh then. */
    @Volatile private var waiting: Queued? = null
    /** The clip that left the phone last; the Mac's acknowledgement turns "on its way" into "delivered". */
    @Volatile private var onItsWay: Queued? = null
    /** When the content that last reached this Mac was copied (ClipDescription.getTimestamp). */
    @Volatile private var handledCopyAt = handledCopyAt
    /** The content this Mac sent us or got from us last. */
    private var known: Known? = null
    /** Id of the clip the Mac confirmed last, and when. */
    private var confirmed: Pair<String, Long>? = null
    private var connectedAt = 0L

    private val _lastSent = MutableStateFlow<String?>(null)
    /** Id of the clip that left last, for a sender waiting for a connection to come up. */
    val lastSent: StateFlow<String?> = _lastSent.asStateFlow()

    val isPausedThere: Boolean get() = pausedThere()

    /** Whether the copy made at [copiedAt] has reached this Mac, or will without any help. */
    fun hasCopy(copiedAt: Long): Boolean =
        copiedAt != 0L && copiedAt in listOf(handledCopyAt, onItsWay?.takeIf { !isKept || it.isFresh }?.copiedAt, waiting?.takeIf { it.isFresh }?.copiedAt)

    /** Whether this Mac has dealt with [hash] last, whenever that was. */
    fun knows(hash: String): Boolean = known?.hash == hash

    /** Whether a copy the user didn't send on purpose is news to this Mac. */
    fun lacks(hash: String, copiedAt: Long): Boolean {
        if (hasCopy(copiedAt)) return false
        val echo = known?.takeIf { it.hash == hash && clock() - it.at < ECHO_MS } ?: return true
        // The same content, copied once more. If the Mac has it, opening the app needn't send it either.
        if (echo.arrived) handled(copiedAt)
        return false
    }

    fun handled(copiedAt: Long) {
        if (copiedAt == 0L || copiedAt == handledCopyAt) return
        handledCopyAt = copiedAt
        onHandled(copiedAt)
    }

    /** Takes the place of whatever was waiting: only the newest copy matters. */
    fun queue(clip: Clip, copiedAt: Long) {
        known = Known(clip.header.sha256, clock(), arrived = false)
        waiting = Queued(clip, copiedAt)
    }

    /** Sends the waiting clip, if there is one and a connection. Safe to call any number of times. */
    fun flush(): Boolean {
        val next = waiting ?: return false
        if (!next.isFresh) {
            waiting = null
            return false
        }
        if (!transmit(next.clip)) return false
        onItsWay = next
        waiting = null
        _lastSent.value = next.clip.id
        return true
    }

    /** The Mac is reached by way of [other] from now on, and so is what waits here, unless that has it already. */
    fun moveTo(other: Outbox) {
        val next = waiting?.takeIf { it.isFresh && other.waiting == null && !other.knows(it.clip.header.sha256) && !other.hasCopy(it.copiedAt) }
        waiting = null
        if (next != null) other.queue(next.clip, next.copiedAt)
    }

    /** The connection broke before the Mac confirmed [clip]. It waits again, but isn't tried forever: its age counts on. */
    fun returned(clip: Clip) {
        val unconfirmed = onItsWay?.takeIf { it.clip.id == clip.id } ?: return
        onItsWay = null
        if (waiting == null) waiting = unconfirmed
    }

    /** The Mac has the clip [id]. Returns it, unless a newer one has already taken its place. */
    fun acknowledged(id: String): Clip? {
        confirmed = id to clock()
        val sent = onItsWay?.takeIf { it.clip.id == id } ?: return null
        onItsWay = null
        handled(sent.copiedAt)
        known = known?.let { if (it.hash == sent.clip.header.sha256) Known(it.hash, it.at, arrived = true) else it }
        return sent.clip
    }

    /** This Mac brought us content with [hash], so it has it. */
    fun brought(hash: String) {
        known = Known(hash, clock(), arrived = true)
    }

    fun connected() {
        connectedAt = clock()
    }

    val connectedFor: Long get() = clock() - connectedAt

    /** Whether the Mac had the clip [id] before we lost touch: whatever it sends now was copied after that. */
    fun hadBeforeConnecting(id: String): Boolean = confirmed?.let { (confirmedId, at) -> confirmedId == id && at < connectedAt } == true

    /** Forgets clips with this content that wait to be sent, or to be sent again. Copied anew, it's to be sent after all. */
    fun drop(condition: (hash: String) -> Boolean) {
        if (waiting?.let { condition(it.clip.header.sha256) } == true) waiting = null
        if (onItsWay?.let { condition(it.clip.header.sha256) } == true) onItsWay = null
        if (known?.let { condition(it.hash) } == true) known = null
    }
}
