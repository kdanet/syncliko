package com.syncliko.network

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.net.InetAddress
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread
import kotlin.test.assertNotNull

/** The least that a computer has to do for a phone: listen, invite, compare statements, pass clips on. Everything under one lock. */
class Desk(private val name: String, private val folder: File) : Computer {
    val identity = SoftIdentity()
    override val key = identity.key
    override var port = 0
        private set
    private lateinit var server: SSLServerSocket
    private lateinit var scope: CoroutineScope
    private val filesScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private inner class Peer(val secured: Secured) {
        val key = secured.peer
        lateinit var wire: Wire
        var pairing: Inviting? = null
        var rounds = 0
        /** Like the reference: from here on nothing but single statements and the hello are expected. */
        var isEqual = false
        val inbox = mutableListOf<Statement>()
        var isUp = false
        val files get() = filesOf(key)
    }

    /** The inviting side of a pairing. */
    private inner class Inviting(val token: ByteArray, val start: PairStart, val startHeader: ByteArray, val peer: Peer) {
        val nonce = randomBytes(32)
        val answer = Message(PairNonce(network?.view?.members?.size ?: 1, false, name, network?.id?.toString(), b64(nonce), "test"))
        var transcript = ByteArray(0)
        var saidYes = false
        var heardYes = false
        fun reveal(r: PairReveal): PairPending? {
            val theirs = unb64(r.nonce)!!
            transcript = PairMath.transcript(PairMath.INVITE, peer.key, key, startHeader, answer.encode().header, theirs, nonce)
            if (b64(PairMath.commit(peer.key, key, theirs)) != start.commit || r.proof != b64(PairMath.joinerProof(token, transcript))) return null
            return PairPending(b64(PairMath.inviterProof(token, transcript)))
        }
    }

    private val lock = Any()
    private fun <T> locked(block: () -> T): T = synchronized(lock) { block() }
    private val peers = mutableListOf<Peer>()
    /** They outlive the connections. */
    private val files = mutableMapOf<Id, Files>()
    private var token: ByteArray? = null
    private var pairing: Inviting? = null
    private val shown = Channel<String>(Channel.UNLIMITED)
    private val clips = Channel<Clip>(Channel.UNLIMITED)
    private val arrived = Channel<File>(Channel.UNLIMITED)
    internal var network: Network? = null
        private set
    private var order = Order()
    private var held: Clip? = null
    private var heldAt = 0L
    /** Clips we were told of or have, and those being fetched. */
    private val seen = mutableSetOf<String>()
    private val fetching = mutableMapOf<String, Pair<ClipHeader, java.io.ByteArrayOutputStream>>()
    /** How often somebody asked for the content of a big clip. */
    var wants = 0
        private set
    /** For tests of what a phone does with a device that behaves in its own way. */
    @Volatile var onMessage: (Header, reply: (Header) -> Unit) -> Boolean = { _, _ -> false }

    private fun now() = System.nanoTime() / 1_000_000

    init { listen() }

    private fun listen() {
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        server = Tls.context(identity, null).serverSocketFactory.createServerSocket(port, 50, InetAddress.getByName("127.0.0.1")) as SSLServerSocket
        server.sslParameters = Tls.parameters(server.sslParameters).apply { needClientAuth = true }
        port = server.localPort
        val listening = server
        thread(isDaemon = true) {
            runCatching {
                while (true) {
                    val socket = listening.accept() as SSLSocket
                    thread(isDaemon = true) {
                        runCatching {
                            socket.startHandshake()
                            locked { Peer(Tls.secured(socket, socket)).let { p -> peers += p; p.wire = Wire(p.secured, scope, ::now, {}, { m -> locked { message(p, m) } }) { locked { closed(p) } } } }
                        }
                    }
                }
            }
        }
    }

    private fun filesOf(key: Id): Files = files.getOrPut(key) {
        Files(key, FolderSinks(File(folder, "$name received")), filesScope, {}) { t -> locked {
            if (filesOf(key).reported(t, peers.firstOrNull { it.key == key && it.isUp }?.wire)) (t.state as? Transfer.State.Done)?.location?.let { arrived.trySend(File(it)) }
        } }
    }

    /** Once for each: the end of a connection that was replaced comes late, when the files already go on over the new one. */
    private fun closed(p: Peer) { if (!peers.remove(p)) return; p.files.detached(); if (pairing?.peer === p) pairing = null }
    private fun drop(p: Peer) { p.wire.close(); closed(p) }

    private fun message(p: Peer, m: Message) {
        if (p !in peers || onMessage(m.header) { p.wire.send(it) }) return
        when (val h = m.header) {
            is PairStart -> {
                val t = token
                if (t == null) { p.wire.send(PairAbort("expired")); return drop(p) }
                if (h.net != null && network != null && h.net != "${network?.id}") { p.wire.send(PairAbort("twoNetworks")); return drop(p) }
                p.pairing = Inviting(t, h, m.raw, p).also { p.wire.send(it.answer) }
            }
            is PairReveal -> {
                val i = p.pairing!!
                val pending = i.reveal(h)
                if (pending == null) { p.wire.send(PairAbort("expired")); return drop(p) }
                token = null
                pairing = i
                shown.trySend(PairMath.digits(i.transcript))
                p.wire.send(pending)
            }
            is PairConfirm -> { p.pairing?.heardYes = true; finish(p) }
            is PairAbort -> drop(p)
            is NetState -> compared(p, h)
            is NetStatement -> Statement.parse(m.payload, unb64(h.sig)!!)!!.let { if (p.isUp || p.isEqual) take(listOf(it), p) else p.inbox += it }
            is NetDone -> if (!p.isEqual) {
                take(p.inbox.toList(), p)
                if (network?.view?.role(p.key) == null) return refuse(p)
                if (++p.rounds == 1) { network?.statements?.forEach { p.wire.send(wrap(it)) }; p.wire.send(NetDone()) } else p.isEqual = true
            }
            is Hello -> {
                if (p.isUp) { order.learn(h.highest); return }
                if (network?.view?.role(p.key) == null) return refuse(p)
                order.learn(h.highest)
                p.isUp = true
                peers.filter { it !== p && it.key == p.key }.forEach(::drop)
                p.wire.send(Hello(appVersion = "0", current = order.current(now()), deviceName = name, features = listOf("files"), highest = order.highest, mode = "auto", now = System.currentTimeMillis(), os = "test", protocolVersion = 2, run = "x", seq = 0))
                p.wire.send(Peers(listOf(Peer(listOf(Endpoint("127.0.0.1", "lan", port)), "$key", name, "test", System.currentTimeMillis()))))
                held?.takeIf { it.id != h.current?.id && now() - heldAt < Protocol.FRESH_MS }?.let { pass(it, listOf(p)) }
                p.files.attached(p.wire)
            }
            is ClipHeader -> {
                order.learn(h.stamp)
                if (!seen.add(h.id)) return p.wire.send(Ack("$key", h.id))
                if (m.payload.size.toLong() == h.size) complete(p, h, m.payload) else { fetching[h.id] = h to java.io.ByteArrayOutputStream(); p.wire.send(Want(h.id, 0)) }
            }
            is ClipChunk -> fetching[h.id]?.let { (header, data) ->
                check(h.offset == data.size().toLong())
                data.write(m.payload)
                if (data.size().toLong() == header.size) { fetching -= h.id; complete(p, header, data.toByteArray()) }
            }
            is Want -> held?.takeIf { it.id == h.id }?.let { clip ->
                wants++
                scope.launch(Dispatchers.IO) {
                    for (at in h.offset.toInt() until clip.content.size step Protocol.CHUNK_SIZE)
                        p.wire.sendClipChunk(ClipChunk(h.id, at.toLong()), clip.content.copyOfRange(at, minOf(at + Protocol.CHUNK_SIZE, clip.content.size)))
                }
            } ?: p.wire.fail("gone", h.id)
            is AskClip -> held?.let { p.wire.send(it.header.copy(id = b64(randomBytes(16)), net = "${network!!.id}", only = listOf("${p.key}"), to = emptyList()), it.content, now()) }
            is FileOffer, is FileAccept, is FileChunk, is FileEnd, is FileProgress, is FileDone, is FileCancel -> p.files.received(m, p.wire, true)
            else -> Unit
        }
    }

    private fun finish(p: Peer) {
        val i = p.pairing ?: return
        if (!i.saidYes || !i.heardYes) return
        val theirs = Id.parse(i.start.net)
        if (theirs == null) spread(network!!.add(identity, p.secured.spki, if (i.start.headless) Role.LIMITED else Role.FULL, i.start.name, i.start.os), null)
        else if (network == null) network = Network.unknown(theirs)
        p.pairing = null
        pairing = null
    }

    private fun wrap(s: Statement) = Message(NetStatement(b64(s.signature)), s.bytes)

    private fun compared(p: Peer, theirs: NetState) {
        val n = network
        val summary = theirs.nets.firstOrNull { it.net == "${n?.id}" }
        if (n == null || summary == null) { p.wire.fail("unauthorized", "no common network"); return drop(p) }
        p.wire.send(NetState(listOf(NetSummary(n.size, "${n.digest}", "${n.id}"))))
        if (summary.digest == "${n.digest}") { p.isEqual = true; return }
        (if (n.view.role(p.key) != null) n.statements else n.proof(key, p.key)).forEach { p.wire.send(wrap(it)) }
        p.wire.send(NetDone())
    }

    private fun take(statements: List<Statement>, from: Peer) {
        network?.take(statements)?.forEach { spread(it, from) }
        peers.filter { it.isUp && network?.view?.role(it.key) == null }.forEach(::refuse)
    }

    private fun spread(id: Id, except: Peer?) { val s = network!!.statements.first { it.id == id }; peers.filter { it !== except && it.isUp }.forEach { it.wire.send(wrap(s)) } }

    private fun refuse(p: Peer) {
        network?.proof(key, p.key)?.forEach { p.wire.send(wrap(it)) }
        p.wire.fail("unauthorized", "not a member")
        drop(p)
    }

    private fun complete(from: Peer, h: ClipHeader, content: ByteArray) {
        check(hex(sha256(content)) == h.sha256)
        from.wire.send(Ack("$key", h.id))
        val clip = Clip(h, content)
        clips.trySend(clip)
        if (!order.received(h.stamp, h.origin, h.id, h.age, now())) return
        held = clip
        heldAt = now() - h.age
        pass(clip, peers.filter { it.key.short !in h.to && "${it.key}" != h.origin })
    }

    /** To full devices only. */
    private fun pass(clip: Clip, to: List<Peer>) {
        val takers = to.filter { it.isUp && network?.view?.role(it.key) == Role.FULL }
        val header = clip.header.copy(net = "${network!!.id}", to = (clip.header.to + key.short + takers.map { it.key.short }).distinct().sorted())
        takers.forEach { it.wire.send(header, clip.content, heldAt) }
    }

    override suspend fun invite(): String = locked { randomBytes(16).let { token = it; Invite(key, it, port, listOf("127.0.0.1")).url() } }
    override suspend fun digits(): String = assertNotNull(withTimeoutOrNull(WAIT_MS) { shown.receive() }, "no digits")
    override suspend fun answer(yes: Boolean) = locked {
        val i = pairing!!
        if (!yes) { i.peer.wire.send(PairAbort("declined")); drop(i.peer); return@locked }
        if (network == null && i.start.net == null) network = Network.start(identity, name, "test")
        i.saidYes = true
        i.peer.wire.send(PairConfirm(network?.id?.toString()))
        finish(i.peer)
    }

    /** As if copied [age] ms ago, with a stamp as low or high as [stamp] says, even one that isn't allowed. */
    fun copy(clip: Clip, age: Long = 0, stamp: Long? = null) = locked {
        val own = order.copied(clip.id, "$key", stamp ?: System.currentTimeMillis(), now() - age)
        seen += clip.id
        heldAt = now() - age
        held = Clip(clip.header.copy(origin = "$key", stamp = maxOf(own, stamp ?: 0)), clip.content).also { pass(it, peers) }
    }

    override suspend fun copyText(text: String) = copy(Clip.text(text))
    override suspend fun copyImage(content: ByteArray) = copy(Clip.image("image/png", content))
    override suspend fun gets(what: String, check: (Clip) -> Boolean): Clip =
        assertNotNull(withTimeoutOrNull(WAIT_MS) { var c = clips.receive(); while (!check(c)) c = clips.receive(); c }, "$name: no $what")
    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class) // isEmpty
    fun gotNothing() = clips.isEmpty
    override suspend fun connected() = locked { peers.filter { it.isUp }.map { it.key }.toSet() }
    override suspend fun remove(key: Id) = locked { spread(network!!.remove(identity, setOf(key)), null); take(emptyList(), peers.firstOrNull() ?: return@locked) }
    override suspend fun sendFile(to: Id, file: File) = locked { val p = peers.first { it.key == to }; p.files.send(DiskFile(file), p.wire); Unit }
    fun send(to: Id, file: FileSource) = locked { filesOf(to).send(file, peers.firstOrNull { it.key == to && it.isUp }?.wire) }
    /** Says something to everybody connected, whatever it is. */
    internal fun say(header: Header, payload: ByteArray = ByteArray(0)) = locked { peers.forEach { it.wire.send(header, payload) } }
    /** What a Mac does with a phone it knows from version 1: lets it in without a pairing. Returns the network. */
    fun letIn(phone: Phone): Id = locked {
        val n = network ?: Network.start(identity, name, "test").also { network = it }
        spread(n.add(identity, phone.identity.spki, Role.FULL, phone.name, "test"), null)
        n.id
    }
    fun heldId() = locked { held?.id }
    internal fun role(id: Id) = locked { network?.view?.role(id) }
    override suspend fun file(): File = assertNotNull(withTimeoutOrNull(WAIT_MS) { arrived.receive() }, "$name: no file")
    override suspend fun restart() { stop(); listen() }

    /** Calls to it are refused from now on. */
    fun stop() {
        server.close()
        locked { peers.toList().forEach { it.wire.abort(); closed(it) }; order = Order(order.highest); held = null }
        scope.cancel()
    }
    fun sayGoodbye() = locked { peers.toList().forEach { it.wire.send(Bye("sleep")); drop(it) } }

    override fun close() { stop(); filesScope.cancel(); clips.cancel() }
}
