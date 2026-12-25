package com.syncliko.network

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.security.GeneralSecurityException
import java.security.ProviderException
import java.util.TreeMap
import kotlin.random.Random

/**
 * A phone in its networks (docs/network/protocol-draft.md). It only calls, is never called and passes nothing on: it keeps
 * connections to a few computers, and those bring the others up to date.
 *
 * All state belongs to the single-threaded [single] context; connections, calls and files report to it.
 */
class Node private constructor(
    private val identity: Identity,
    private val config: Config,
    private val storage: Storage,
    private val sinks: FileSinks,
    private val scope: CoroutineScope,
    private val clock: () -> Long,
    private val onFrame: () -> Unit,
    private val log: (String) -> Unit,
    saved: Saved,
) {
    class Config(
        val name: String,
        val os: String,
        val version: String,
        /** Joins as a limited device unless the other side chooses otherwise. */
        val headless: Boolean = false,
        /** How many computers of each network to stay connected to; see [setLinks]. */
        val links: Int = 3,
        /** Types of images this device can show besides PNG and JPEG. */
        val images: List<String> = emptyList(),
    )

    private sealed interface Phase {
        class Joining(val pairing: Pairing) : Phase
        /** We sent our summary, or are swapping statements. */
        class Syncing : Phase {
            var hasSummary = false
            var done = 0
            /** Networks of which only our proof went out so far. */
            var partial = emptyList<Network>()
            val inbox = mutableListOf<Statement>()
            var inboxBytes = 0
            /** What our summary spoke of. The networks may have changed before the answer comes. */
            val summed = mutableMapOf<Id, Pair<Id, Set<Id>>>()
            /** Statements the other side has or was sent. What we learn meanwhile from others or sign here isn't among them. */
            val told = mutableSetOf<Id>()
        }
        /** Statements are equal, our hello is out; waiting for the other one. */
        data object Greeting : Phase
        class Up(var hello: Hello, var highest: Long) : Phase
    }

    private class Conn(val id: Long, val peer: Id, val spki: ByteArray, val isOverlay: Boolean, var nets: Set<Id>, var phase: Phase, var opened: Long) {
        lateinit var wire: Wire
        var pinged = opened
        /** We asked for a sign of life then, and it has to come before [deadline]; 0 if we aren't waiting. */
        var probed = 0L
        var deadline = 0L
        /** Big clips on their way out. */
        var serving = 0
        val hello: Hello? get() = (phase as? Phase.Up)?.hello
        val isUp get() = phase is Phase.Up
    }

    private class Dial(var next: Long) { var wait = 0L; var busy = false; /** It said goodbye. */ var asleep = false }
    private class Held(val clip: Clip, val nets: List<Id>, val at: Long, val own: Boolean)
    private class Fetch(val header: ClipHeader, val at: Long, var from: Conn, /** When something last came. */ var active: Long) {
        var data: ByteArray? = null
        var size = 0
        /** Others who have it, in case the first one goes away. */
        val spare = ArrayDeque<Conn>()
    }
    /** A device on the local network whose key we learn only by calling it. */
    private class Found(var places: List<Endpoint>, var nets: Set<Id>) { var key: Id? = null; var next = 0L; var busy = false }

    private val single = Dispatchers.IO.limitedParallelism(1)
    /** This device. */
    val key: Id = identity.key
    private val me = key

    private val networks = saved.readNetworks().toMutableList()
    private val known = saved.devices.mapNotNull { (k, v) -> Id.parse(k)?.let { it to v } }.toMap(TreeMap())
    private val order = Order(saved.highest)
    private var mode = if (saved.paused) Mode.PAUSED else Mode.AUTO
    private var savedText = ""

    private val run = b64(randomBytes(9))
    private var seq = 0L
    private var links = config.links
    private var ticker: Job? = null
    private var lastTick = 0L
    /** Counts the stops: calls made before the last one no longer count. */
    private var era = 0
    private val races = mutableSetOf<Race>()

    private val conns = LinkedHashMap<Long, Conn>()
    private var lastConn = 0L
    private val dials = mutableMapOf<Id, Dial>()
    private val found = LinkedHashMap<String, Found>()
    private val informed = mutableSetOf<Id>()
    /** From [join] to the end of the pairing: tells one attempt from the next. */
    private var attempt: Any? = null

    private var held: Held? = null
    /** Our own big copies, for those who still want to fetch them. */
    /** What may still be asked for, and in which networks. */
    private val kept = ArrayDeque<Pair<Clip, List<Id>>>()
    private val seen = ArrayDeque<String>()
    private var fetch: Fetch? = null
    private val asked = mutableSetOf<Id>()
    /** Automatic copies wait until then: after a long absence the others may know of a removal. 0 if they don't have to. */
    private var holdUntil = 0L
    private val files = mutableMapOf<Id, Files>()

    private val _state = MutableStateFlow(status())
    val state: StateFlow<Status> = _state.asStateFlow()
    private val _events = MutableSharedFlow<Event>(extraBufferCapacity = 1024, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    val events: SharedFlow<Event> = _events.asSharedFlow()

    // ---- commands

    /** The screen is on, or the app is open: connect. Also skips the waiting between attempts if it's running already. */
    fun start() = post {
        if (ticker == null) {
            // Whoever said goodbye may be back. Nobody calls a phone to say so.
            dials.values.forEach { it.asleep = false }
            lastTick = clock()
            ticker = scope.launch(single) {
                while (true) {
                    guarded { tick() }
                    delay(TICK_MS)
                }
            }
        }
        wake()
        publish()
    }

    /** The screen is off: say goodbye and hang up. Returns once that's sent, after a second at most. */
    suspend fun stop() {
        val wires = on {
            era++
            ticker?.cancel()
            ticker = null
            races.toList().forEach { it.cancel() }
            dials.values.forEach { it.busy = false }
            found.values.forEach { it.busy = false }
            if (attempt != null) pairingFailed(PairError.LOST, tell = true)
            conns.values.toList().map { c ->
                c.wire.send(Bye("sleep"))
                hangUp(c, "stopped")
                c.wire
            }.also { save(); publish() }
        }
        withTimeoutOrNull(1_000) { wires.forEach { it.join() } }
    }

    /** Another network, or none: connections are checked and calls start anew. Nothing happens unless it's running. */
    fun networkChanged() = post { if (ticker != null) wake() }

    /** How many computers to stay connected to, in each network: a few on Wi-Fi, one on mobile data. */
    fun setLinks(count: Int) = post { links = maxOf(1, count) }

    /**
     * What the app found on the local network under [Protocol.SERVICE]: the name of the instance, the `t` of its TXT record, and
     * where it is. Devices of other networks are ignored.
     */
    fun found(instance: String, tags: String, hosts: List<String>, port: Int) = post {
        val nets = networks.filter { it.view.role(me) != null && tag(it.id, instance) in tags.split(',') }.map { it.id }.toSet()
        val places = hosts.filter(::isUsable).map { endpoint(it, port) }.take(MAX_PLACES)
        if (nets.isEmpty() || places.isEmpty() || port !in 1..65535) return@post
        val f = found.getOrPut(instance) { Found(places, nets) }
        f.places = places
        f.nets = nets
        if (found.size > 64) found.remove(found.keys.first())
        f.key?.let { learnPlaces(it, places) }
    }

    /**
     * Pairs with the device that shows [invite]. [Event.Compare] or [Event.PairingFailed] follows.
     *
     * A phone that already has devices asks first: does the new one share the clipboard with all of them, or only with this phone,
     * like a computer at work? The latter is [separate]: a network of its own. [net] says which of several networks "all" means.
     * With none given it's the first one this phone may add to.
     *
     * There's something to choose only if the other device has no network yet. With [separate] null it's asked, and in that case
     * [Event.Choice] comes instead of the digits.
     */
    fun join(invite: String, separate: Boolean? = false, net: Id? = null) = post {
        if (attempt != null) return@post emit(Event.PairingFailed(PairError.BUSY))
        val i = Invite.parse(invite)
        if (i == null || i.key == me) return@post emit(Event.PairingFailed(PairError.BAD_INVITE))
        val ours = if (separate != false) null else networks.firstOrNull { (net == null || it.id == net) && it.view.role(me) == Role.FULL }
        if (net != null && ours == null && separate == false) return@post emit(Event.PairingFailed(PairError.NOT_ALLOWED))
        // A device that is paired once more isn't counted twice.
        val card = Card(cleanName(config.name), cleanName(config.os), config.headless, ours?.id, ours?.view?.members?.keys?.count { it != i.key } ?: 1)
        val attempt = Any().also { attempt = it }
        start()
        call(i.hosts.map { endpoint(it, i.port) }, i.key) { secured, place ->
            if (this.attempt !== attempt) return@call secured?.abort() ?: Unit
            if (secured == null || place == null) return@call pairingFailed(PairError.UNREACHABLE, tell = false)
            know(i.key) { copy(endpoints = (listOf(place) + endpoints).distinct().take(MAX_PLACES)) }
            val pairing = Pairing(i, me, card, asks = separate == null && networks.any { it.view.role(me) == Role.FULL && it.view.members.size > 1 })
            open(secured, emptySet(), Phase.Joining(pairing)).wire.send(pairing.start)
        }
    }

    /** The user compared the digits. [limited] overrides what the new device asked for, if this one adds it. */
    fun answer(yes: Boolean, limited: Boolean? = null) = post {
        // Once only: to the other side a second yes after its own is a mistake, and it hangs up.
        val (c, pairing) = joining()?.takeIf { it.second.isProven && !it.second.saidYes } ?: return@post
        if (!yes) return@post pairingFailed(PairError.DECLINED, tell = true)
        if (limited != null && pairing.adds) pairing.decide(limited)
        pairing.saidYes = true
        c.wire.send(pairing.confirm)
        finishPairing(c, pairing)
    }

    /** The user gave up on a pairing before or after comparing the digits. */
    fun cancelJoin() = post { if (attempt != null) pairingFailed(PairError.DECLINED, tell = true) }

    /**
     * [key] has let this phone into [net] and said so over a connection that is trusted already: goes there for the statements, as
     * after a pairing that was cut short. Until it answers it isn't in [Status.devices]. May be called again with other addresses.
     */
    fun expect(key: Id, net: Id, name: String, hosts: List<String>, port: Int) = post {
        val old = known[key]
        val places = hosts.filter(::isUsable).map { endpoint(it, port) }
        val isIn = role(net, me) != null && role(net, key) != null
        if (key == me || port !in 1..65535) return@post
        if (net(net) == null) networks += Network.unknown(net)
        know(key) { copy(name = cleanName(name), endpoints = (places + endpoints).distinct().take(MAX_PLACES), off = false, promised = if (isIn) null else "$net") }
        // It has just been heard of, so it's there.
        if (known[key] != old) dials.getOrPut(key) { Dial(0) }.run { asleep = false; wait = 0; next = minOf(next, clock()) }
        save()
        publish()
    }

    /** "These are mine": lets devices back in that dropped out with the one that had added them. Null if that worked. */
    suspend fun adopt(keys: Set<Id>): Refused? = on {
        val news = mutableListOf<Pair<Network, Id>>()
        var refused: Refused? = null
        for (key in keys) {
            val n = networks.firstOrNull { n -> n.view.orphans.any { it.key == key } }
            val entry = n?.view?.entry(key)
            val problem = if (n == null || entry == null) Refused.NO_SUCH_DEVICE else changing { news += n to n.add(identity, entry.spki, entry.role, entry.name, entry.os) }
            refused = problem ?: refused
        }
        tell(news)
        refused
    }

    /**
     * Removes devices from every network they share with this one. [keys] are all that shouldn't stay, including what a stolen
     * device had added: the app has shown who that is. Null if that worked.
     */
    suspend fun remove(keys: Set<Id>): Refused? = on {
        // Not in yet, but on the way: nothing to sign, it just isn't called any more.
        val expected = keys.filter { known[it]?.promised != null }
        expected.forEach { know(it) { copy(promised = null) } }
        networks.removeAll { n -> n.size == 0 && known.values.none { it.promised == "${n.id}" } }
        conns.values.filter { it.peer in expected && !it.isUp }.forEach { hangUp(it, "removed") }
        if (expected.isNotEmpty() && networks.none { n -> n.view.role(me) != null && keys.any { n.view.role(it) != null } }) { changed(); null } else remove(keys, networks)
    }

    /** Leaves [net], or all networks. The devices there keep the rest, and this one forgets it. Null if that worked. */
    suspend fun leave(net: Id? = null): Refused? = on {
        val leaving = networks.filter { net == null || it.id == net }
        val refused = remove(setOf(me), leaving)
        if (refused != Refused.KEY_FAILED) forget(leaving)
        refused
    }

    /** Forgets every network without telling anybody. The others have to be paired again. */
    fun startOver() = post { forget(networks.toList()) }

    /** Nothing goes to a device that is switched off, or comes from it. */
    fun switch(key: Id, on: Boolean) = post {
        know(key) { copy(off = !on) }
        if (on) dials -= key else conns.values.filter { it.peer == key }.forEach { hangUp(it, "switched off") }
        changed()
    }

    fun setMode(mode: Mode) = post {
        this.mode = mode
        if (mode == Mode.PAUSED) fetch = null else files.forEach { (key, f) -> up(key)?.wire?.let(f::resumed) }
        save()
        greetAgain()
        publish()
    }

    /** Sends a copy made here, with [only] to these devices alone. Returns to how many it went directly. */
    suspend fun copy(clip: Clip, only: Set<Id> = emptySet()): Int = on {
        if (clip.content.size > Protocol.MAX_CLIP_SIZE) return@on 0
        val now = clock()
        val header = clip.header.copy(
            net = "", only = only.map { "$it" }.ifEmpty { null }, origin = "$me", stamp = order.copied(clip.id, "$me", System.currentTimeMillis(), now), to = emptyList(),
        )
        note(clip.id)
        hold(Held(Clip(header, clip.content), networks.filter { it.view.role(me) != null }.map { it.id }, now, own = true))
        save()
        sendHeld()
    }

    /** The user deleted copies made here, or all: whoever hasn't got them by now doesn't get them. */
    fun forgetCopies(ids: Set<String>? = null) = post {
        if (held?.let { it.own && (ids == null || it.clip.id in ids) } == true) held = null
        kept.removeAll { (clip, _) -> ids == null || clip.id in ids }
    }

    /** The newest copy this device knows. */
    suspend fun current(): Clip? = on { held?.clip }

    /** Asks the others for the clipboard. False if nobody is connected. A limited device gets it once somebody there says yes. */
    suspend fun ask(): Boolean = on { conns.values.filter { it.isUp && !isLimited(it.peer) }.onEach { it.wire.send(AskClip()) }.isNotEmpty() }

    /** The answer to [Event.Asked]. */
    fun give(key: Id, yes: Boolean) = post { giveTo(key, yes) }

    /** Sends a file to one device, now or as soon as it's connected. Returns the id of the transfer. */
    suspend fun sendFile(to: Id, source: FileSource): String = on {
        filesOf(to).send(source, up(to)?.wire).also { if (to !in members()) files.remove(to)?.cancelAll() }
    }

    fun cancelFile(id: String) = post { files.entries.firstOrNull { (key, f) -> f.cancel(id, up(key)?.wire) } }

    /** Takes a file that a limited device offers. */
    fun allowFile(id: String) = post { files.forEach { (key, f) -> f.allow(id, up(key)?.wire) } }

    // ---- state

    private suspend fun <T> on(block: () -> T): T = withContext(single) { block() }
    private fun post(block: () -> Unit) { scope.launch(single) { guarded(block) } }
    private fun emit(e: Event) { _events.tryEmit(e) }
    private fun publish() { _state.value = status() }

    /** What others send must not end the app, whatever it does here. */
    private inline fun guarded(block: () -> Unit): Boolean = try {
        block()
        true
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        log("unexpected: $e")
        emit(Event.Error(e.toString()))
        false
    }

    private fun save() {
        val text = Saved(order.highest, mode == Mode.PAUSED, networks.filter { it.size > 0 }.map(::SavedNetwork), known.mapKeys { "${it.key}" }).text()
        if (text == savedText) return
        try {
            storage.save(text)
            savedText = text
        } catch (e: Exception) {
            emit(Event.Error("can't save: $e"))
        }
    }

    private fun know(key: Id, change: Known.() -> Known) { known[key] = (known[key] ?: Known()).change() }
    private fun net(id: Id) = networks.firstOrNull { it.id == id }
    private fun role(net: Id, key: Id): Role? = net(net)?.view?.role(key)
    /** Networks both we and [key] belong to. */
    private fun shared(key: Id): Set<Id> = networks.filter { it.view.role(me) != null && it.view.role(key) != null }.map { it.id }.toSet()
    private fun isOff(key: Id) = known[key]?.off == true
    private fun isLimited(key: Id) = shared(key).none { role(it, key) == Role.FULL }
    private fun up(key: Id) = conns.values.firstOrNull { it.peer == key && it.isUp }

    /** Everybody in our networks, this device included. */
    private fun members(): Map<Id, Pair<Member, List<Id>>> {
        val out = TreeMap<Id, Pair<Member, List<Id>>>()
        for (n in networks) {
            if (n.view.role(me) == null) continue
            for (m in n.view.members.values) {
                val old = out[m.key]
                out[m.key] = (if (old == null || old.first.role < m.role) m else old.first) to old?.second.orEmpty() + n.id
            }
        }
        return out
    }

    private fun nameOf(key: Id): String = when {
        key == me -> cleanName(config.name)
        else -> known[key]?.name?.ifEmpty { null } ?: networks.firstNotNullOfOrNull { it.view.entry(key) }?.name ?: key.short
    }

    private fun status(): Status {
        fun device(m: Member, nets: List<Id>): Device {
            val k = known[m.key] ?: Known()
            val c = up(m.key)
            val link = when { c == null -> Link.AWAY; c.hello?.mode == Mode.PAUSED.code -> Link.PAUSED; c.isOverlay -> Link.OVERLAY; else -> Link.CONNECTED }
            return Device(m.key, nameOf(m.key), k.os.ifEmpty { m.os }, m.role == Role.LIMITED, if (m.addedBy == m.key) null else nameOf(m.addedBy), m.addedBy.takeIf { it != m.key }, link, k.seen, k.off, nets, m.key in informed, k.endpoints)
        }
        val members = members()
        val ours = networks.filter { it.view.role(me) != null }
        return Status(
            me, nameOf(me), ticker != null, mode, ours.map { it.id }, members[me]?.first?.role == Role.LIMITED,
            members.values.filter { it.first.key != me }.map { (m, nets) -> device(m, nets) },
            ours.flatMap { n -> n.view.orphans.map { device(it, listOf(n.id)) } },
            ours.associate { it.id to it.view.removed }.filterValues { it.isNotEmpty() },
        )
    }

    // ---- changing the networks

    /** Runs something that signs. */
    private inline fun changing(block: () -> Unit): Refused? = try {
        block()
        null
    } catch (e: RefusedException) {
        e.why
    } catch (e: GeneralSecurityException) {
        log("can't sign: $e")
        Refused.KEY_FAILED
    } catch (e: ProviderException) { // Keystore's other way to say so
        log("can't sign: $e")
        Refused.KEY_FAILED
    }

    private fun remove(keys: Set<Id>, from: List<Network>): Refused? {
        val news = mutableListOf<Pair<Network, Id>>()
        var refused: Refused? = null
        for (n in from) if (keys.any { n.view.role(it) != null }) refused = changing { news += n to n.remove(identity, keys) } ?: refused
        val isDone = news.isNotEmpty()
        tell(news)
        return refused ?: if (isDone) null else Refused.NO_SUCH_DEVICE
    }

    /** Saves what we signed, passes it on and acts on it. */
    private fun tell(news: List<Pair<Network, Id>>) {
        save()
        news.forEach { (n, id) -> spread(n, setOf(id), null) }
        changed()
    }

    private fun forget(gone: List<Network>) {
        networks.removeAll(gone)
        val ids = gone.map { "${it.id}" }
        known.replaceAll { _, k -> if (k.promised in ids) k.copy(promised = null) else k }
        changed()
    }

    /** Something about the networks changed: save, tell, and cut off whoever is out. */
    private fun changed() {
        known.replaceAll { key, k ->
            val net = Id.parse(k.promised)?.let(::net)
            // Somebody may keep a promise in whose name it is no longer to speak: it's called once more, and hears of its removal.
            if (k.promised != null && (net == null || net.view.role(me) != null && net.view.role(key) != null)) k.copy(promised = null) else k
        }
        save()
        informed.clear()
        for (c in conns.values.toList()) {
            if (!c.isUp && c.phase != Phase.Greeting) continue
            val shared = shared(c.peer)
            if (shared.isEmpty() || isOff(c.peer)) {
                refuse(c)
            } else {
                informed += c.peer
                c.nets = shared
            }
        }
        val members = members().keys
        files.keys.filter { it !in members }.forEach { files.remove(it)?.cancelAll() }
        dials.keys.retainAll { it in members || known[it]?.promised != null }
        publish()
    }

    /** Passes statements on to everybody connected who may not have them. */
    private fun spread(n: Network, ids: Set<Id>, except: Conn?) {
        val out = n.statements.filter { it.id in ids }.map(::wrap)
        for (c in conns.values) if (c !== except && n.id in c.nets && (c.isUp || c.phase == Phase.Greeting)) out.forEach(c.wire::send)
    }

    // ---- pairing

    private fun joining(): Pair<Conn, Pairing>? = conns.values.firstNotNullOfOrNull { c -> (c.phase as? Phase.Joining)?.let { c to it.pairing } }

    private fun pairingFailed(why: PairError, tell: Boolean, event: Event = Event.PairingFailed(why)) {
        attempt = null
        joining()?.first?.let { c ->
            conns -= c.id
            if (tell) c.wire.send(PairAbort(why.code))
            c.wire.close()
        }
        emit(event)
    }

    private fun pairingMessage(c: Conn, pairing: Pairing, m: Message) {
        try {
            when (val h = m.header) {
                is PairNonce -> c.wire.send(pairing.answered(h, m.raw))
                is PairPending -> {
                    pairing.pending(h)
                    // Only now that the inviting side has asked its user do we show the digits.
                    // The other one may be a Mac that brings its old phones along, or one that is in our network already.
                    val isIn = pairing.mine.net != null && pairing.mine.net == pairing.other.net
                    val devices = pairing.mine.devices + if (isIn) 1 else pairing.other.devices.coerceIn(1, Network.MAX_ADDS)
                    emit(Event.Compare(pairing.digits, pairing.other.name, pairing.other.os, devices, pairing.adds, if (pairing.adds) pairing.other.headless else pairing.mine.headless))
                }
                is PairConfirm -> { pairing.confirmed(h); finishPairing(c, pairing) }
                is PairAbort -> pairingFailed(PairError.of(h.reason), tell = false)
                is ErrorMessage, is Bye -> pairingFailed(PairError.LOST, tell = false)
                else -> throw PairingFailed(PairError.SUSPICIOUS)
            }
        } catch (e: PairingFailed) {
            if (e.why == PairError.CHOICE) pairingFailed(e.why, tell = true, Event.Choice(pairing.other.name, pairing.other.os, pairing.other.headless)) else pairingFailed(e.why, tell = true)
        }
    }

    /** Both users agree. One side adds the other, and comparing statements follows on the same connection. */
    private fun finishPairing(c: Conn, p: Pairing) {
        if (!p.saidYes || !p.heardYes) return
        val id = (if (p.adds) p.mine.net else p.other.net) ?: return pairingFailed(PairError.SUSPICIOUS, tell = true)
        if (p.adds) {
            val n = net(id)
            var added: Id? = null
            val refused = if (n == null) Refused.NOT_ALLOWED else changing { added = n.add(identity, c.spki, if (p.other.headless) Role.LIMITED else Role.FULL, p.other.name, p.other.os) }
            if (n == null || refused != null) return pairingFailed(when (refused) { Refused.FULL -> PairError.FULL; Refused.KEY_FAILED -> PairError.KEY_FAILED; else -> PairError.NOT_ALLOWED }, tell = true)
            save()
            spread(n, setOfNotNull(added), null)
        } else if (net(id) == null) {
            networks += Network.unknown(id)
        }
        know(c.peer) { copy(name = p.other.name, os = p.other.os, off = false, promised = if (role(id, me) == null) "$id" else null) }
        attempt = null
        save()
        c.nets = setOf(id)
        c.phase = Phase.Syncing()
        // People take their time to compare digits. What follows gets the usual time all the same.
        c.opened = clock()
        emit(Event.Paired(c.peer, p.other.name))
        publish()
        summarise(c)
    }

    // ---- comparing statements

    private fun summarise(c: Conn) {
        val sync = c.phase as? Phase.Syncing ?: return
        val ours = c.nets.mapNotNull(::net)
        ours.forEach { n -> sync.summed[n.id] = n.digest to n.statements.map { it.id }.toSet() }
        c.wire.send(NetState(ours.map { NetSummary(it.size, "${it.digest}", "${it.id}") }))
    }

    private fun compared(c: Conn, theirs: NetState) {
        val sync = c.phase as? Phase.Syncing
        if (sync == null || sync.hasSummary) return hangUp(c, "unexpected summary")
        val both = theirs.nets.mapNotNull { s -> Id.parse(s.net)?.takeIf { it in c.nets }?.let(::net)?.to(Id.parse(s.digest)) }
        if (both.isEmpty()) {
            c.wire.fail("unauthorized", "no common network")
            return hangUp(c, "no common network")
        }
        sync.hasSummary = true
        c.nets = both.map { it.first.id }.toSet()
        // By what we said, not by what we have now: the other side decides by the same two, so both go on in the same way.
        if (both.all { (n, digest) -> sync.summed[n.id]?.first == digest }) {
            both.forEach { (n, _) -> sync.told += sync.summed[n.id]?.second.orEmpty() }
            return agreed(c)
        }
        // What a member lacks it gets at once; anybody else only what shows that we belong.
        val (members, others) = both.map { it.first }.partition { it.view.role(c.peer) != null }
        sync.partial = others
        members.forEach { sendAll(c, it.statements) }
        others.forEach { sendAll(c, it.proof(me, c.peer)) }
        c.wire.send(NetDone())
    }

    /** Removals first, so that whoever stops halfway knows who is out. */
    private fun sendAll(c: Conn, statements: Collection<Statement>) = statements.sortedBy { it.body !is Body.Remove }.forEach {
        (c.phase as? Phase.Syncing)?.told?.add(it.id)
        c.wire.send(wrap(it))
    }

    private fun wrap(s: Statement) = Message(NetStatement(b64(s.signature)), s.bytes)

    private fun statement(c: Conn, m: Message, h: NetStatement) {
        val s = unb64(h.sig)?.let { Statement.parse(m.payload, it) } ?: return
        when (val p = c.phase) {
            is Phase.Syncing -> {
                p.inboxBytes += s.bytes.size + s.signature.size
                // Anybody can get this far, also somebody who only repeats what a computer here announces.
                if (p.inbox.size >= 4 * Network.MAX_STATEMENTS || p.inboxBytes > MAX_INBOX) return hangUp(c, "too many statements")
                p.inbox += s
                p.told += s.id
            }
            is Phase.Up, Phase.Greeting -> take(listOf(s), c)
            is Phase.Joining -> Unit
        }
    }

    /** Takes over what is new, whoever brings it, and passes it on. */
    private fun take(incoming: List<Statement>, from: Conn) {
        val before = members().keys
        // Those of a network we get to know only now are no news.
        val wasIn = networks.filter { it.view.role(me) != null }
        val news = networks.map { it to it.take(incoming) }.filter { it.second.isNotEmpty() }
        if (news.isEmpty()) return
        save()
        news.forEach { (n, ids) -> spread(n, ids, from) }
        for (n in wasIn) if (n.view.role(me) == null) emit(Event.Removed(n.id, n.view.removedBy(me)?.let(::nameOf) ?: "?"))
        for (n in wasIn) if (n.view.role(me) != null) for (m in n.view.members.values) if (m.key !in before) emit(Event.Joined(m.key, m.name, nameOf(m.addedBy)))
        changed()
    }

    private fun done(c: Conn) {
        val sync = c.phase as? Phase.Syncing ?: return
        if (!sync.hasSummary) return hangUp(c, "unexpected end")
        take(sync.inbox.toList(), c)
        sync.inbox.clear()
        if (++sync.done == 1) {
            // Second round: whoever turned out to belong gets the rest.
            sync.partial.filter { it.view.role(c.peer) != null }.forEach { sendAll(c, it.statements) }
            c.wire.send(NetDone())
        } else {
            agreed(c)
        }
    }

    private fun agreed(c: Conn) {
        val shared = c.nets intersect shared(c.peer)
        if (shared.isEmpty() || isOff(c.peer)) {
            refuse(c)
            // Its statements say that one of us is out again.
            return if (shared.isEmpty()) forgetPromise(c.peer) else Unit
        }
        c.nets = shared
        // Signed here or heard from others while we compared, for instance a removal: it went only to those already connected.
        (c.phase as? Phase.Syncing)?.let { sync -> c.nets.mapNotNull(::net).forEach { n -> sendAll(c, n.statements.filter { it.id !in sync.told }) } }
        c.phase = Phase.Greeting
        informed += c.peer
        seq++
        c.wire.send(hello())
    }

    /** It let us in, but not in the end. */
    private fun forgetPromise(key: Id) {
        val net = known[key]?.promised ?: return
        networks.removeAll { it.size == 0 && "${it.id}" == net }
        know(key) { copy(promised = null) }
        changed()
        // Not while the user is pairing another device: that one is doing fine.
        if (attempt == null) emit(Event.PairingFailed(PairError.LOST))
    }

    /** Whoever is out is told why. */
    private fun refuse(c: Conn) {
        val told = (c.phase as? Phase.Syncing)?.told.orEmpty()
        c.nets.mapNotNull(::net).flatMap { it.proof(me, c.peer) }.filter { it.id !in told }.forEach { c.wire.send(wrap(it)) }
        c.wire.fail("unauthorized", "not a member")
        hangUp(c, "not a member")
    }

    // ---- hello

    private fun hello() = Hello(
        config.version, order.current(clock()), nameOf(me), listOf("files"), order.highest, config.images, mode.code, System.currentTimeMillis(), cleanName(config.os),
        Protocol.VERSION, run, seq,
    )

    /** Tells connected devices what changed about us, for instance a higher stamp. */
    private fun greetAgain(except: Conn? = null) { val h = hello(); conns.values.forEach { if (it.isUp && it !== except) it.wire.send(h) } }

    private fun greeted(c: Conn, h: Hello) {
        val limited = isLimited(c.peer)
        if (!limited && !order.learn(h.highest)) return hangUp(c, "a stamp out of range")
        when (val p = c.phase) {
            is Phase.Up -> {
                val old = p.hello
                p.hello = h
                know(c.peer) { copy(name = cleanName(h.deviceName)) }
                if (!limited) passOnHighest(c, h.highest)
                if (old.mode != h.mode && h.mode == Mode.AUTO.code) bringUpToDate(c)
                publish()
            }
            Phase.Greeting -> {
                if (h.protocolVersion != Protocol.VERSION) return hangUp(c, "protocol version ${h.protocolVersion}")
                conns.values.filter { it !== c && it.peer == c.peer && it.phase !is Phase.Joining }.forEach { hangUp(it, "replaced") }
                connected(c, h, limited)
            }
            else -> hangUp(c, "unexpected hello")
        }
    }

    private fun connected(c: Conn, h: Hello, limited: Boolean) {
        val now = clock()
        val wall = System.currentTimeMillis()
        c.phase = Phase.Up(h, h.highest)
        know(c.peer) { copy(name = cleanName(h.deviceName), os = cleanName(h.os), seen = wall) }
        dials[c.peer]?.asleep = false
        log("connected to ${nameOf(c.peer)}")
        val skew = h.now - wall
        if (skew !in -120_000..120_000) emit(Event.WrongClock(nameOf(c.peer), skew))

        val theirs = h.current?.takeIf { !limited && it.stamp in 0..MAX_STAMP }
        if (theirs != null) {
            order.raised(theirs.id, theirs.stamp)
            restamp(theirs.id, theirs.stamp)
        }
        // Only a copy made here: with a higher stamp the others would need it from us, and a phone passes nothing on. It may not be
        // the newest any more, if that came too late for the clipboard.
        val raised = held?.takeIf { it.own && it.clip.id == order.current(now)?.id }?.let { order.settle(theirs, now) }
        if (raised != null) {
            restamp(held?.clip?.id, raised)
            greetAgain()
        } else if (!limited) {
            passOnHighest(c, h.highest)
        }
        save()
        shareAddresses(c)
        introduce(c.peer)
        bringUpToDate(c)
        files[c.peer]?.attached(c.wire)
        publish()
    }

    private fun restamp(id: String?, stamp: Long) {
        val h = held ?: return
        if (h.clip.id == id && h.clip.header.stamp < stamp) held = Held(Clip(h.clip.header.copy(stamp = stamp), h.clip.content), h.nets, h.at, h.own)
    }

    private fun passOnHighest(from: Conn, highest: Long) {
        val ups = conns.values.mapNotNull { c -> (c.phase as? Phase.Up)?.let { c to it } }
        if (ups.any { (c, p) -> c !== from && p.highest < highest }) greetAgain(from)
        ups.forEach { (_, p) -> p.highest = maxOf(p.highest, highest) }
    }

    /** A clip doesn't leave its network, but what is copied in our other ones has to count as newer here all the same. */
    private fun tellStamp(net: Id, stamp: Long) {
        for (c in conns.values) (c.phase as? Phase.Up)?.takeIf { it.highest < stamp }?.let { p ->
            p.highest = stamp
            if (net !in c.nets) c.wire.send(hello())
        }
    }

    /** Who else we know and where they are. Our own card has no addresses: nobody can call a phone. */
    private fun shareAddresses(c: Conn) {
        val cards = mutableListOf(Peer(emptyList(), "$me", nameOf(me), cleanName(config.os), System.currentTimeMillis()))
        if (!isLimited(c.peer) && !isLimited(me)) {
            val others = c.nets.mapNotNull(::net).flatMap { it.view.members.keys }.toSet() - me - c.peer
            cards += others.mapNotNull(::card)
        }
        // In pieces: a header has at most 64 KiB.
        cards.chunked(16).forEach { c.wire.send(Peers(it)) }
    }

    private fun card(key: Id): Peer? = known[key]?.takeIf { it.endpoints.isNotEmpty() }?.let { Peer(it.endpoints, "$key", it.name, it.os, it.seen) }

    /**
     * Tells the others where a device is that has just connected. They got our list before it was on it, and without Bonjour they have
     * nobody else to ask.
     */
    private fun introduce(peer: Id) {
        val card = card(peer)?.takeIf { !isLimited(me) } ?: return
        for (c in conns.values) {
            if (c.phase is Phase.Up && c.peer != peer && !isLimited(c.peer) && c.nets.any { net(it)?.view?.role(peer) != null }) c.wire.send(Peers(listOf(card)))
        }
    }

    private fun learnAddresses(c: Conn, peers: List<Peer>) {
        val members = members()
        val limited = isLimited(c.peer)
        for (p in peers.take(64)) {
            val key = Id.parse(p.key)?.takeIf { it != me && it in members } ?: continue
            // A limited device speaks only for itself, or it could put false addresses in place of everybody's.
            if (limited && key != c.peer) continue
            val k = known[key]
            // A device knows best about itself; others only fill in what is newer.
            if (key != c.peer && k != null && k.endpoints.isNotEmpty() && k.seen >= p.seen) continue
            val new = p.endpoints.filter { it.port in 1..65535 && it.host.length in 1..255 && isUsable(it.host) }.map { endpoint(it.host, it.port) }.take(MAX_PLACES)
            know(key) { copy(name = name.ifEmpty { cleanName(p.name) }, endpoints = (new + endpoints).distinct().take(MAX_PLACES)) }
        }
        save()
        publish()
    }

    /** Not a link-local address: its scope means nothing elsewhere. */
    private fun isUsable(host: String) = !Regex("(?i)fe[89ab].*:.*").matches(host)

    private fun learnPlaces(key: Id, places: List<Endpoint>) {
        know(key) { copy(endpoints = (places + endpoints).distinct().take(MAX_PLACES)) }
        dials.getOrPut(key) { Dial(0) }.run { asleep = false; wait = 0; next = minOf(next, clock()) }
    }

    // ---- clips

    /** Who gets a clip of [net] from us directly. */
    private fun takers(net: Id, header: ClipHeader): List<Conn> = conns.values.filter { c ->
        val mode = c.hello?.mode
        val wanted = header.only?.contains("${c.peer}") ?: (mode == Mode.AUTO.code && role(net, c.peer) == Role.FULL)
        c.isUp && net in c.nets && mode != Mode.PAUSED.code && wanted
    }

    /** Sends our current copy to everybody connected, or to one device. Returns to how many. */
    private fun sendHeld(one: Conn? = null): Int {
        val held = held?.takeIf { it.own } ?: return 0
        val now = clock()
        if (mode == Mode.PAUSED || now < holdUntil && held.clip.header.only == null) return 0
        val sent = mutableSetOf<Id>()
        for (net in held.nets) {
            val to = takers(net, held.clip.header).filter { (one == null || it === one) && it.peer !in sent }
            if (to.isEmpty()) continue
            // Whoever is switched off here shouldn't get it from somebody else either.
            val off = known.filterValues { it.off }.keys
            val header = held.clip.header.copy(net = "$net", to = (to.map { it.peer } + me + off).map { it.short }.distinct().sorted())
            for (c in to) {
                c.wire.send(header, held.clip.content, held.at)
                sent += c.peer
                // It looks connected, but nothing came for a while: find out now, and send it again on the next connection.
                if (now - c.wire.heard > 20_000) probe(c, 10_000)
            }
        }
        return sent.size
    }

    /** Our current copy, if it's fresh and the device doesn't have it. */
    private fun bringUpToDate(c: Conn) {
        val held = held ?: return
        if (c.hello?.current?.id == held.clip.id || clock() - held.at > Protocol.FRESH_MS || held.clip.header.only != null) return
        sendHeld(c)
    }

    private fun hold(h: Held) {
        held = h
        if (h.own) keep(h.clip, h.nets)
    }

    /** Small ones travel with their header, and nobody asks us for those of others. */
    private fun keep(clip: Clip, nets: List<Id>) {
        if (clip.content.size <= Protocol.CHUNK_SIZE) return
        kept += clip to nets
        if (kept.size > 2) kept.removeFirst()
    }

    private fun note(id: String) { seen += id; if (seen.size > 128) seen.removeFirst() }

    private fun clip(c: Conn, h: ClipHeader, first: ByteArray) {
        val net = Id.parse(h.net)?.takeIf { it in c.nets } ?: return
        if (mode == Mode.PAUSED || h.size !in 0..Protocol.MAX_CLIP_SIZE || h.id.length !in 1..64) return
        val limited = role(net, c.peer) != Role.FULL
        if (!limited) {
            if (!order.learn(h.stamp)) return hangUp(c, "a stamp out of range")
            tellStamp(net, h.stamp)
        }
        if (h.id in seen || h.origin == "$me") {
            if (!limited) { order.raised(h.id, h.stamp); restamp(h.id, h.stamp) }
            return c.wire.send(Ack("$me", h.id))
        }
        if (h.only?.contains("$me") == false) return
        val now = clock()
        val at = now - h.age.coerceIn(0, YEAR_MS)
        if (first.size.toLong() == h.size) return complete(c, h, first, at)
        if (first.isNotEmpty()) return
        // A big one: only one device sends the content, and only the newest copy matters. What a limited one says about its
        // stamp doesn't count.
        val header = if (limited) h.copy(stamp = 0) else h
        val old = fetch
        if (old?.header?.id == h.id) { if (old.from !== c && c !in old.spare) old.spare += c; return }
        if (old == null || old.header.stamp < header.stamp || now - old.active > 30_000) {
            fetch = Fetch(header, at, c, now)
            c.wire.send(Want(h.id, 0))
        }
    }

    private fun chunk(c: Conn, chunk: ClipChunk, data: ByteArray) {
        val f = fetch?.takeIf { it.header.id == chunk.id && it.from === c } ?: return
        if (chunk.offset != f.size.toLong() || f.size + data.size > f.header.size) return fetchElsewhere(f)
        // All at once, but only when something comes: growing would need twice the room.
        val all = f.data ?: try { ByteArray(f.header.size.toInt()).also { f.data = it } } catch (_: OutOfMemoryError) { fetch = null; return log("no memory for ${f.header.id}") }
        data.copyInto(all, f.size)
        f.size += data.size
        if (data.isNotEmpty()) f.active = clock()
        if (f.size == all.size) { fetch = null; complete(c, f.header, all, f.at) }
    }

    /** The device we were fetching from doesn't have it any more. Goes on with another one that announced it. */
    private fun fetchElsewhere(f: Fetch) {
        while (true) {
            f.from = f.spare.removeFirstOrNull() ?: run { fetch = null; return }
            if (f.from.isUp && f.from.id in conns) { f.active = clock(); return f.from.wire.send(Want(f.header.id, f.size.toLong())) }
        }
    }

    private fun complete(c: Conn, h: ClipHeader, content: ByteArray, at: Long) {
        // A big one took a while: the device may have been removed from that network since.
        val net = Id.parse(h.net)?.takeIf { it in c.nets } ?: return
        if (hex(sha256(content)) != h.sha256) return c.wire.fail("hashMismatch", h.id)
        c.wire.send(Ack("$me", h.id))
        note(h.id)
        val clip = Clip(h, content)
        if (role(net, c.peer) != Role.FULL) return emit(Event.Offered(clip, nameOf(c.peer)))
        val from = Id.parse(h.origin)?.takeIf { it in members() } ?: c.peer
        // Not from a device that is switched off here, by whatever way it came.
        if (isOff(from)) return
        val now = clock()
        val apply = order.received(h.stamp, h.origin, h.id, now - at, now) && now - at < Protocol.FRESH_MS
        if (apply) hold(Held(clip, listOf(net), at, own = false))
        emit(Event.Received(clip, nameOf(from), apply))
    }

    private fun want(c: Conn, w: Want) {
        // Only to those it is meant for, and only in a network it was shared in: everybody hears the id of our current copy.
        val clip = kept.firstOrNull { (clip, nets) ->
            clip.id == w.id && nets.any { it in c.nets && role(it, c.peer)?.let { role -> clip.header.only?.contains("${c.peer}") ?: (role == Role.FULL) } == true }
        }?.first
        // Each keeps a piece in memory while it waits for its turn.
        if (clip == null || w.offset !in 0..clip.content.size || c.serving >= MAX_SERVING) return c.wire.fail("gone", w.id)
        c.serving++
        scope.launch(Dispatchers.IO) {
            try {
                for (offset in w.offset.toInt() until clip.content.size step Protocol.CHUNK_SIZE) {
                    c.wire.sendClipChunk(ClipChunk(w.id, offset.toLong()), clip.content.copyOfRange(offset, minOf(offset + Protocol.CHUNK_SIZE, clip.content.size)))
                }
            } finally {
                post { c.serving-- }
            }
        }
    }

    private fun giveTo(key: Id, yes: Boolean) {
        asked -= key
        val c = up(key) ?: return
        val held = held
        if (!yes || held == null) return c.wire.fail("rejected", if (yes) "nothing copied yet" else "declined")
        val net = c.nets.firstOrNull { it in held.nets } ?: return c.wire.fail("rejected", "nothing copied in this network")
        val clip = Clip(held.clip.header.copy(id = b64(randomBytes(16)), net = "$net", only = listOf("$key"), to = emptyList()), held.clip.content)
        keep(clip, listOf(net))
        // Asked for on purpose, so its age doesn't matter.
        c.wire.send(clip.header, clip.content, clock())
    }

    // ---- files

    private fun filesOf(key: Id) = files.getOrPut(key) {
        Files(key, sinks, scope, { emit(Event.File(it)) }, { mode == Mode.PAUSED }) { t -> post { if (files[key]?.reported(t, up(key)?.wire) == true) emit(Event.File(t)) } }
    }

    // ---- connections

    private fun open(secured: Secured, nets: Set<Id>, phase: Phase): Conn {
        val c = Conn(++lastConn, secured.peer, secured.spki, secured.isOverlay, nets, phase, clock())
        conns[c.id] = c
        c.wire = Wire(secured, scope, clock, onFrame, { m -> withContext(single) { received(c, m) } }) { why -> post { if (c.id in conns) closed(c, why) } }
        return c
    }

    private fun received(c: Conn, m: Message) {
        if (c.id !in conns) return
        if (!guarded { message(c, m) } && c.id in conns) hangUp(c, "unexpected failure")
    }

    private fun message(c: Conn, m: Message) {
        (c.phase as? Phase.Joining)?.let { return pairingMessage(c, it.pairing, m) }
        val h = m.header
        when (h) {
            is NetState -> return compared(c, h)
            is NetStatement -> return statement(c, m, h)
            is NetDone -> return done(c)
            is Hello -> return greeted(c, h)
            is Bye -> {
                if (h.reason == "sleep") dials.getOrPut(c.peer) { Dial(0) }.asleep = true
                return hangUp(c, "said goodbye")
            }
            is Pong -> return
            else -> Unit
        }
        if (!c.isUp) {
            if (h is ErrorMessage) {
                if (h.code == "unauthorized") forgetPromise(c.peer)
                hangUp(c, "refused: ${h.message}")
            } else {
                hangUp(c, "not a member yet")
            }
            return
        }
        when (h) {
            is Peers -> learnAddresses(c, h.peers)
            is ClipHeader -> clip(c, h, m.payload)
            is ClipChunk -> chunk(c, h, m.payload)
            is Want -> want(c, h)
            is Ack -> emit(Event.Delivered(h.id, nameOf(Id.parse(h.device) ?: c.peer)))
            is RequestLatest -> bringUpToDate(c)
            // At once, unless the copy was meant for others only. Paused, nothing leaves.
            is AskClip -> when {
                mode == Mode.PAUSED -> c.wire.fail("rejected", "paused")
                !isLimited(c.peer) -> giveTo(c.peer, held?.clip?.header?.only?.contains("${c.peer}") != false)
                asked.add(c.peer) -> emit(Event.Asked(c.peer, nameOf(c.peer)))
            }
            is FileOffer, is FileAccept, is FileChunk, is FileEnd, is FileProgress, is FileDone, is FileCancel -> filesOf(c.peer).received(m, c.wire, trusted = !isLimited(c.peer))
            is ErrorMessage -> when (h.code) {
                "gone" -> fetch?.let { if (it.from === c && it.header.id == h.message) fetchElsewhere(it) }
                "rejected" -> emit(Event.Declined(nameOf(c.peer)))
            }
            else -> Unit
        }
    }

    /** Ends a connection after everything queued for it is written. */
    private fun hangUp(c: Conn, why: String) {
        c.wire.close()
        closed(c, why)
    }

    private fun closed(c: Conn, why: String) {
        if (c.phase is Phase.Joining) return pairingFailed(PairError.LOST, tell = false)
        if (conns.remove(c.id) == null) return
        log("${nameOf(c.peer)}: $why")
        val now = clock()
        val d = dials.getOrPut(c.peer) { Dial(now) }
        // A connection that comes to nothing, or dies right after it's made, must not turn into a storm of calls.
        if (c.isUp && now - c.opened > 10_000) { d.wait = 0; d.next = now } else d.later(now)
        asked -= c.peer
        fetch?.let { if (it.from === c) fetchElsewhere(it) }
        if (!c.isUp) {
            // Found on the local network and not convinced this time.
            if (c.peer !in members()) found.values.filter { it.key == c.peer }.forEach { it.key = null; it.next = now + 60_000 }
            return
        }
        know(c.peer) { copy(seen = System.currentTimeMillis()) }
        if (up(c.peer) == null) files[c.peer]?.detached()
        publish()
    }

    private fun Dial.later(now: Long) {
        wait = (wait * 2).coerceIn(1_000, 60_000)
        next = now + (wait * Random.nextDouble(0.8, 1.2)).toLong()
    }

    /** Asks for a sign of life. Without one the connection ends in [ms]: a dead one can look alive for minutes. */
    private fun probe(c: Conn, ms: Long) {
        if (c.deadline == 0L) { c.probed = clock(); c.deadline = c.probed + ms }
        c.wire.send(Ping(System.currentTimeMillis()))
    }

    private fun wake() {
        val now = clock()
        dials.values.forEach { it.next = now; it.wait = 0 }
        found.values.forEach { it.next = now }
        val ups = conns.values.filter { it.isUp }
        ups.forEach { if (now - it.wire.heard > 5_000) probe(it, 3_000) }
        // The others may know of a removal by now. Compare with whoever answers before anything goes out by itself.
        val last = known.values.maxOfOrNull { it.seen } ?: 0
        if (ups.isEmpty() && last != 0L && System.currentTimeMillis() - last > 3_600_000) holdUntil = now + 3_000
    }

    private fun tick() {
        val now = clock()
        // Nobody told us that we slept, but the clock did.
        if (now - lastTick > 30_000) wake()
        lastTick = now
        for (c in conns.values.toList()) {
            val p = c.phase
            val heard = c.wire.heard
            // With a file or a big clip on its way over a slow link the answer may be late.
            if (c.deadline != 0L && heard >= c.probed) c.deadline = 0
            else if (c.deadline in 1..now && isBusy(c) && now - heard < 30_000) c.deadline = heard + 30_000
            when {
                p is Phase.Joining -> if (now - c.opened > (if (p.pairing.hasAnswer) 300_000 else 15_000)) pairingFailed(if (p.pairing.hasAnswer) PairError.EXPIRED else PairError.LOST, tell = true)
                !c.isUp -> if (now - c.opened > 15_000) hangUp(c, "too slow")
                now - heard > 120_000 || c.wire.isStuck(now) || c.deadline in 1..now -> { c.wire.abort(); closed(c, "silent") }
                now - c.pinged >= 45_000 -> { c.pinged = now; c.wire.send(Ping(System.currentTimeMillis())) }
            }
        }
        if (holdUntil != 0L && now >= holdUntil) {
            holdUntil = 0
            conns.values.filter { it.isUp }.forEach(::bringUpToDate)
        }
        fetch?.let { if (now - it.active > 60_000) fetchElsewhere(it) }
        trim(now)
        callOthers(now)
    }

    private fun isBusy(c: Conn) = files[c.peer]?.isBusy == true || c.serving > 0 || fetch?.from === c

    /**
     * Hangs up on one computer if there are more than needed: after a file, or on mobile data. Limited ones go first, because nothing
     * comes through them, then the latest.
     */
    private fun trim(now: Long) {
        val idle = conns.values.filter { it.isUp && !isBusy(it) }
        val spare = idle.filter { c -> now - c.opened > 2_000 && c.nets.all { net -> idle.count { net in it.nets } > links } }
        val c = spare.maxWithOrNull(compareBy({ isLimited(it.peer) }, { it.opened })) ?: return
        c.wire.send(Bye("quit"))
        hangUp(c, "one too many")
    }

    /**
     * Whether another connection makes sense in one of [nets]: each gets up to [links] computers, through which the others are
     * reached, and one more while a file waits for it. A full device doesn't have to wait for a limited one to go.
     */
    private fun hasRoom(nets: Set<Id>, key: Id?, limited: Boolean): Boolean {
        val taken = conns.values.map { it.peer }.toSet() + dials.filterValues { it.busy }.keys - setOfNotNull(key)
        val extra = if (key != null && files[key]?.isBusy == true) 1 else 0
        return nets.any { net -> taken.count { role(net, it) == Role.FULL || limited && role(net, it) != null } < links + extra }
    }

    private fun callOthers(now: Long) {
        val promised = known.filterValues { it.promised != null }.keys
        // The ones that let the others in come first, and among them those that were here last.
        val order = members().values.map { it.first }.sortedWith(compareBy({ it.role != Role.FULL }, { -(known[it.key]?.seen ?: 0) })).map { it.key }
        for (key in (order + promised).distinct()) {
            if (key == me || isOff(key) || conns.values.any { it.peer == key }) continue
            val d = dials.getOrPut(key) { Dial(now) }
            // A call wakes a sleeping Mac, but not through Tailscale.
            val places = known[key]?.endpoints.orEmpty().filter { !d.asleep || it.kind == "overlay" }
            if (d.busy || now < d.next || places.isEmpty() || key !in promised && !hasRoom(shared(key), key, isLimited(key))) continue
            d.busy = true
            call(places, key) { secured, place ->
                d.busy = false
                if (secured == null || place == null) return@call d.later(clock())
                if (conns.values.any { it.peer == key }) return@call secured.abort()
                reached(secured, place, networks.filter { it.view.knows(key) || "${it.id}" == known[key]?.promised }.map { it.id }.toSet())
            }
        }
        // Whoever announces one of our networks and isn't known yet: maybe somebody else added it.
        for (f in found.values) {
            // A few at a time: each address takes a thread, and anybody can announce anything.
            if (found.values.count { it.busy } >= MAX_FOUND_CALLS) break
            if (f.key != null || f.busy || now < f.next || !hasRoom(f.nets, null, limited = false)) continue
            f.busy = true
            f.next = now + 5_000
            call(f.places, null) { secured, place ->
                f.busy = false
                if (secured == null || place == null) { f.next = clock() + 15_000; return@call }
                f.key = secured.peer
                if (secured.peer == me) return@call secured.abort()
                if (members().containsKey(secured.peer)) learnPlaces(secured.peer, f.places)
                if (conns.values.any { it.peer == secured.peer } || isOff(secured.peer)) return@call secured.abort()
                if (!hasRoom(f.nets, secured.peer, limited = false)) {
                    if (secured.peer !in members()) f.key = null // still to be heard once there is room
                    return@call secured.abort()
                }
                reached(secured, place, f.nets)
            }
        }
    }

    private fun reached(secured: Secured, place: Endpoint, nets: Set<Id>) {
        // The address that worked comes first next time.
        if (secured.peer in known) know(secured.peer) { copy(endpoints = (listOf(place) + endpoints).distinct().take(MAX_PLACES)) }
        summarise(open(secured, nets.filter { net(it) != null }.toSet(), Phase.Syncing()))
    }

    private fun call(places: List<Endpoint>, expected: Id?, then: (Secured?, Endpoint?) -> Unit) {
        val race = Race(identity, places, expected)
        races += race
        val started = era
        scope.launch(single) {
            val result = race.run(scope)
            races -= race
            if (started != era) { result?.first?.abort(); return@launch }
            if (result == null) log("no answer: ${race.problem}")
            guarded { then(result?.first, result?.second) }
        }
    }

    companion object {
        private const val TICK_MS = 500L
        private const val YEAR_MS = 365 * 86_400_000L
        private const val MAX_PLACES = 8
        private const val MAX_SERVING = 4
        private const val MAX_FOUND_CALLS = 4
        /** Far more than the statements of a network that is full. */
        private const val MAX_INBOX = 8 * 1_048_576

        /** What a device announces for each of its networks on the local network, so that only members recognise it. */
        internal fun tag(net: Id, instance: String) = b64(sha256("tag".encodeToByteArray(), net.bytes, instance.encodeToByteArray())).take(12)

        /**
         * Reads what is saved and makes a node that waits for [start]. It lives as long as [scope]. Throws if [storage] or
         * [identity] can't be read; the app tries again later or says so, but doesn't begin anew by itself.
         */
        suspend fun open(
            identity: Identity,
            config: Config,
            storage: Storage,
            sinks: FileSinks,
            scope: CoroutineScope,
            /** ms on a clock that keeps running in deep sleep (Android: SystemClock.elapsedRealtime), or old copies look fresh after it. */
            clock: () -> Long,
            /** Called for every incoming frame (lets the app hold a short wake lock while data arrives). */
            onFrame: () -> Unit = {},
            /** For the log only. */
            log: (String) -> Unit = {},
        ): Node = withContext(Dispatchers.IO) { Node(identity, config, storage, sinks, scope, clock, onFrame, log, Saved.parse(storage.load())) }
    }
}
