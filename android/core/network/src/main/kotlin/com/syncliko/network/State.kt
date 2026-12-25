package com.syncliko.network

enum class Mode(internal val code: String) {
    AUTO("auto"),
    /** Copies come only when asked for. */
    ASK("ask"),
    PAUSED("paused"),
}

enum class Link {
    CONNECTED,
    /** Connected through Tailscale or the like. */
    OVERLAY,
    /** Connected, but syncing is paused there. */
    PAUSED,
    /** Not connected directly. Copies may still travel through the others: a phone doesn't call everybody. */
    AWAY,
}

data class Device(
    val key: Id,
    val name: String,
    val os: String,
    /** Gets nothing by itself and can't add or remove others. The default for servers. */
    val limited: Boolean,
    /** Null for the one that started the network. */
    val addedBy: String?,
    /** The same by its key: names may be alike. */
    val adder: Id?,
    val link: Link,
    /** When it was last connected, by the wall clock in ms; 0 if never. */
    val seen: Long,
    /** Switched off here: nothing goes there or comes from there. */
    val off: Boolean,
    val nets: List<Id>,
    /** Has compared statements with us since the last change, so it knows for instance who was removed. */
    val informed: Boolean,
    /** Where it was reached or may be. */
    val endpoints: List<Endpoint> = emptyList(),
)

data class Status(
    val key: Id,
    val name: String,
    /** Between [Node.start] and [Node.stop]. */
    val running: Boolean = false,
    val mode: Mode = Mode.AUTO,
    /** The networks this device belongs to. */
    val nets: List<Id> = emptyList(),
    /** This device is a limited one. */
    val limited: Boolean = false,
    val devices: List<Device> = emptyList(),
    /** Let in once, now out because the device that added them is. "Are these yours?", with nothing ticked: [Node.adopt]. */
    val orphans: List<Device> = emptyList(),
    /** Who was removed from which of [nets]. The app may know one of them in another way, too, where nobody has told. */
    val removed: Map<Id, Set<Id>> = emptyMap(),
)

sealed interface Event {
    /**
     * Compare [digits] with the other screen, then [Node.answer]. [devices] will share the clipboard. If this one [adds] the other,
     * it does so as [limited] unless the user chooses otherwise; if not, it says how this one joins.
     */
    data class Compare(val digits: String, val name: String, val os: String, val devices: Int, val adds: Boolean, val limited: Boolean) : Event
    data class Paired(val key: Id, val name: String) : Event
    data class PairingFailed(val why: PairError) : Event
    /** The device to join has no network yet, but this one has: ask which one it's for, and [Node.join] again. Its code is still good. */
    data class Choice(val name: String, val os: String, val limited: Boolean) : Event
    /** Somebody else added a device to our network. */
    data class Joined(val key: Id, val name: String, val by: String) : Event
    /** This device was removed from a network. */
    data class Removed(val net: Id, val by: String) : Event
    /** [apply]: it belongs on the clipboard; otherwise only in Recent. */
    data class Received(val clip: Clip, val from: String, val apply: Boolean) : Event
    /** From a limited device: show it, don't apply it. */
    data class Offered(val clip: Clip, val from: String) : Event
    data class Delivered(val id: String, val to: String) : Event
    /** A limited device asks for the clipboard: [Node.give]. */
    data class Asked(val key: Id, val name: String) : Event
    /** The answer to [Node.ask] is no. */
    data class Declined(val by: String) : Event
    data class File(val transfer: Transfer) : Event
    /** A device's clock is off by this many ms. */
    data class WrongClock(val name: String, val by: Long) : Event
    /** Something here went wrong, for instance nothing could be saved. */
    data class Error(val message: String) : Event
}
