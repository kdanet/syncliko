package com.syncliko.android.sync

import com.syncliko.protocol.Clip
import com.syncliko.protocol.SynclikoProtocol

/** What became of a copy at one Mac. */
enum class Fate { SENT, WAITING, PAUSED, HAS_IT }

/** What the node says about a clip from one of its networks. It knows best what is newest there, but nothing of the old Macs. */
class NetCopy(val net: String, val isNewest: Boolean, /** ms since it was copied, by a clock that everybody can trust. */ val age: Long)

/** What to do with a clip from another device. */
enum class Incoming {
    /** Known already. */
    IGNORE,
    /** Older than what's on the clipboard. */
    RECENT_ONLY,
    TAKE,
}

/**
 * Who gets what. A copy made on this phone goes to every Mac that lacks it, and once to the node, which knows the devices of the
 * networks. One from another device goes to the phone only, never on to the others. Not thread-safe: the controller runs every call on one thread, the same as for [Outbox].
 */
class ClipRouter(private val deviceId: String, private val clock: () -> Long) {
    /** What's on the clipboard as far as we know. */
    private class Current(val clip: Clip, val copiedAt: Long, val fromMac: String?, val at: Long) {
        val hash: String get() = clip.header.sha256
    }

    private var current: Current? = null
    /** Ids of clips already received. A Mac may offer one again after a reconnect. */
    private val receivedIds = ArrayDeque<String>()
    /** The content that last came from each network. */
    private val fromNets = HashMap<String, String>()

    /**
     * Sends a copy made on this phone to [macs], or queues it for those that are away.
     *
     * @param copiedAt the clipboard timestamp of this content, 0 if it's not from there.
     * @param force the user asked for it, so it goes whatever it is; otherwise only to Macs that haven't got it.
     * @param record called before it leaves, if any Mac lacks it.
     */
    fun send(clip: Clip, copiedAt: Long, force: Boolean, macs: List<Outbox>, record: () -> Unit): Map<Outbox, Fate> {
        val hash = clip.header.sha256
        // Not a copy the user made, but what a Mac just put on the clipboard: some Androids drop our mark on it.
        if (!force && current?.let { it.fromMac != null && it.hash == hash && clock() - it.at < ECHO_MS } == true) {
            macs.forEach { it.handled(copiedAt) }
            return macs.associateWith { Fate.HAS_IT }
        }
        val lacking = macs.filter { force || it.lacks(hash, copiedAt) }
        if (lacking.isNotEmpty()) record()
        // Paused there, the Mac takes nothing, and the user is told so instead of finding an old copy there later.
        val takers = lacking.filterNot { it.isPausedThere }
        if (takers.isNotEmpty()) current = Current(clip, copiedAt, null, clock())
        takers.forEach { it.queue(clip, copiedAt) }
        return macs.associateWith { mac ->
            when (mac) {
                !in lacking -> Fate.HAS_IT
                !in takers -> Fate.PAUSED
                else -> if (mac.flush()) Fate.SENT else Fate.WAITING
            }
        }
    }

    /** What has become of [clip] by now at a Mac that didn't get it at once. */
    fun review(clip: Clip, mac: Outbox, fate: Fate): Fate = when {
        fate != Fate.WAITING -> fate
        mac.lastSent.value == clip.id || mac.flush() -> Fate.SENT
        mac.isPausedThere -> Fate.PAUSED
        else -> Fate.WAITING
    }

    /** @param net null if it's from a Mac connected the old way. */
    fun receive(clip: Clip, mac: Outbox, net: NetCopy? = null): Incoming {
        // Offered again after a reconnect, or our own clip coming back: applying it would undo whatever was copied since.
        if (clip.header.origin == deviceId || clip.id in receivedIds) return Incoming.IGNORE
        receivedIds.addLast(clip.id)
        while (receivedIds.size > 32) receivedIds.removeFirst()
        val hash = clip.header.sha256
        val hadIt = if (net == null) mac.knows(hash) else fromNets.put(net.net, hash) == hash || (current?.fromMac == null && mac.knows(hash))
        if (current?.let { it.hash == hash && clock() - it.at < (if (hadIt) ECHO_MS else TWIN_MS) } == true) {
            // On the clipboard already. Macs share theirs among themselves (Universal Clipboard), so the same copy arrives
            // from each of them, some of them late. The one that had it and sends it again was asked to by its user.
            mac.brought(hash)
            return Incoming.IGNORE
        }
        // Both sides copied something while apart. The newer copy wins on both; the other one only goes to Recent.
        val isOld = if (net == null) isOlderThanOurs(clip, mac) else !net.isNewest || isOlderThanAnOldMacs(clip, net)
        return if (isOld) Incoming.RECENT_ONLY else Incoming.TAKE
    }

    /** [clip] from [mac] is on the clipboard now. */
    fun taken(clip: Clip, mac: Outbox) {
        current = Current(clip, 0, mac.macId, clock())
        mac.brought(clip.header.sha256)
    }

    /**
     * Whether what a Mac brings along right after reconnecting was copied before what the clipboard holds now. Only then:
     * the clocks of two devices are good enough to order copies minutes apart, not seconds.
     */
    private fun isOlderThanOurs(clip: Clip, mac: Outbox): Boolean {
        // Big clips arrive later than they were offered: allow for a slow link.
        if (mac.connectedFor > CATCH_UP_MS + clip.content.size / CATCH_UP_BYTES_PER_MS) return false
        val ours = current?.takeIf { it.fromMac != mac.macId }?.clip ?: return false
        // The Mac had ours before we lost touch, so this was copied after it, whatever the clocks say.
        if (mac.hadBeforeConnecting(ours.id)) return false
        return clip.header.createdAt < ours.header.createdAt
    }

    /** The node has compared it with copies of our own and of its networks, so only what an old Mac brought is left. */
    private fun isOlderThanAnOldMacs(clip: Clip, net: NetCopy): Boolean {
        val ours = current?.takeIf { it.fromMac != null && it.fromMac != NetworkLink.ID } ?: return false
        // Copied after that one had arrived here, it's newer, whatever the clocks say.
        return net.age > clock() - ours.at && clip.header.createdAt < ours.clip.header.createdAt
    }

    /** The user removed clips with these contents from Recent: what hasn't left yet doesn't leave any more. */
    fun removed(hashes: Set<String>, macs: Collection<Outbox>) {
        macs.forEach { it.drop(hashes::contains) }
        val gone = current?.takeIf { it.hash in hashes } ?: return
        // It's still on the clipboard. Opening the app mustn't find it there and bring it back.
        macs.forEach { it.handled(gone.copiedAt) }
        current = null
    }

    /** Syncing was paused, or there's no Mac left: nothing from before slips out later. */
    fun reset(macs: Collection<Outbox>) {
        macs.forEach { mac -> mac.drop { true } }
        current = null
    }

    private companion object {
        /** Universal Clipboard offers a copy for 2 minutes, and the Mac that takes it keeps it for a phone that's away. */
        const val TWIN_MS = 120_000L + SynclikoProtocol.LATEST_MAX_AGE_MS
        const val CATCH_UP_MS = 5_000L
        const val CATCH_UP_BYTES_PER_MS = 100
    }
}
