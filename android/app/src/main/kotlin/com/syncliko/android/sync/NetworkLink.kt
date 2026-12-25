package com.syncliko.android.sync

import com.syncliko.android.core.NetDevice
import com.syncliko.android.core.NetworkIdentity
import com.syncliko.android.core.NetworkMemory
import com.syncliko.android.core.isPlainImage
import com.syncliko.android.core.remembered
import com.syncliko.android.core.updated
import com.syncliko.network.Event
import com.syncliko.network.FileSink
import com.syncliko.network.FileSinks
import com.syncliko.network.Id
import com.syncliko.network.Link
import com.syncliko.network.Mode
import com.syncliko.network.Node
import com.syncliko.network.Refused
import com.syncliko.network.Status
import com.syncliko.network.Storage
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipAssembler
import com.syncliko.protocol.ClipHeader
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.FileOffer
import com.syncliko.protocol.base64UrlEncode
import com.syncliko.protocol.sha256Hex
import com.syncliko.transport.FileSource
import com.syncliko.transport.FileTransfers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException
import com.syncliko.network.Clip as NetClip
import com.syncliko.network.FileSource as NetFileSource
import com.syncliko.transport.FileSinks as OldFileSinks

/**
 * This phone in the networks of its devices (protocol 2), as the rest of the app needs it. The [Node] does the work. It can be
 * opened only once the phone's key is there, so until then this shows the devices as they were and keeps what it's asked to do.
 *
 * To be called on one thread, the main one, except for what has to do with copies: that belongs to the clip thread.
 */
class NetworkLink(
    val identity: NetworkIdentity,
    private val config: Node.Config,
    private val storage: Storage,
    private val memory: NetworkMemory,
    private val sinks: OldFileSinks,
    private val scope: CoroutineScope,
    private val clock: () -> Long,
    private val onFrame: () -> Unit,
    /** An image as PNG or JPEG, with its type. */
    private val convert: (ByteArray) -> Pair<String, ByteArray>?,
    private val log: (String) -> Unit,
    /** Something about [devices] changed. Called from any thread. */
    private val onChange: () -> Unit,
    /** Called one after the other, on a background thread. */
    private val onEvent: suspend (Event) -> Unit,
) {
    @Volatile private var node: Node? = null
    private var nodeScope: CoroutineScope? = null
    /** For when the node is there. */
    private val pending = mutableListOf<(Node) -> Unit>()
    private var isPaused = false
    private var links = config.links

    /** Between [start] and [stop]. */
    private var isRunning = false
    @Volatile private var isSearching = false
    private var search: Job? = null

    private val _devices = MutableStateFlow(memory.devices.map(::NetState))
    /** All devices of our networks, and computers of those we are out of. */
    val devices: StateFlow<List<NetState>> = _devices.asStateFlow()
    private val _orphans = MutableStateFlow(emptyList<NetDevice>())
    /** "Are these yours?" */
    val orphans: StateFlow<List<NetDevice>> = _orphans.asStateFlow()
    /** Networks the user has left here, so nobody has to be told. */
    private val left = mutableSetOf<String>()

    /** The devices on a list with the Macs that are connected the old way. */
    fun with(macs: List<MacState>): List<DeviceState> = allDevices(macs, _devices.value, isSearching)

    val isOpen: Boolean get() = node != null
    val hasConnection: Boolean get() = _devices.value.any { it.link != Link.AWAY }

    /** What a Mac with 0.6 needs to let this phone into its network. Null as long as the key isn't there. */
    val netKey: String? get() = if (identity.isLoaded) base64UrlEncode(identity.spki) else null

    /**
     * Reads the key and what the node remembers. Throws if either can't be read at the moment.
     *
     * @param mayReplace the user is pairing and has nothing to lose: if it's broken for good, begin anew.
     * @param setAside gets rid of a state that can't be read.
     */
    suspend fun open(mayReplace: Boolean = false, setAside: () -> Unit = {}) {
        val isNew = mayReplace && withContext(Dispatchers.IO) { identity.replaceIfBroken() }
        if (isNew) close()
        if (node != null) return
        val inner = CoroutineScope(scope.coroutineContext + SupervisorJob(scope.coroutineContext.job))
        val opened = try {
            withContext(Dispatchers.IO) {
                identity.load()
                try {
                    make(inner)
                } catch (e: Exception) {
                    if (!mayReplace) throw e
                    log("can't read the networks, beginning anew: $e")
                    setAside()
                    make(inner)
                }
            }
        } catch (e: Exception) {
            inner.cancel()
            throw e
        }
        // Somebody else was faster.
        if (node != null) return inner.cancel()
        nodeScope = inner
        // Before anything is asked of it, or the answer might be missed.
        inner.launch(Dispatchers.Default, CoroutineStart.UNDISPATCHED) { opened.events.collect(::handle) }
        node = opened
        remember(opened.state.value)
        inner.launch { opened.state.collect(::remember) }
        opened.setMode(if (isPaused) Mode.PAUSED else Mode.AUTO)
        opened.setLinks(links)
        pending.toList().also { pending.clear() }.forEach { it(opened) }
        if (isRunning) opened.start()
    }

    /** Whatever goes wrong with one, the next ones still have to be heard. */
    private suspend fun handle(event: Event) {
        try {
            onEvent(event)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            log("can't handle ${event.javaClass.simpleName}: $e")
        }
    }

    private suspend fun make(scope: CoroutineScope) = Node.open(identity, config, storage, Sinks(sinks), scope, clock, onFrame, log)

    private fun close() {
        nodeScope?.cancel()
        nodeScope = null
        node = null
    }

    @Synchronized
    private fun remember(status: Status) {
        val key = "${status.key}"
        val why = if (memory.ownKey.let { it == null || it == key }) NetDevice.Lost.REMOVED else NetDevice.Lost.NEW_KEY
        val old = _devices.value.map { it.device }
        val devices = old.updated(status, left, why)
        if (devices != old || memory.ownKey != key) {
            memory.devices = devices
            memory.ownKey = key
        }
        val now = status.devices.associateBy { "${it.key}" }
        _devices.value = devices.map { d -> now[d.id]?.let { NetState(d, it.link, it.seen, it.informed, it.endpoints) } ?: NetState(d) }
        _orphans.value = status.orphans.map { it.remembered() }
        if (hasConnection) isSearching = false
        onChange()
    }

    private fun tell(action: (Node) -> Unit) { node?.let(action) ?: pending.add(action) }

    // region Lifecycle

    /** The screen is on: connect. Again, it skips the waiting between attempts. */
    fun start() {
        val wasRunning = isRunning
        isRunning = true
        node?.start()
        if (wasRunning || hasConnection || _devices.value.isEmpty()) return
        isSearching = true
        search?.cancel()
        search = scope.launch {
            delay(SEARCH_MS)
            isSearching = false
            onChange()
        }
        onChange()
    }

    /** The screen is off: say goodbye. */
    fun stop() {
        isRunning = false
        search?.cancel()
        isSearching = false
        // Undispatched, here and below: it's in the node's queue when this returns, before whatever comes next.
        node?.let { scope.launch(start = CoroutineStart.UNDISPATCHED) { it.stop() } }
        onChange()
    }

    /** Another network of the other kind: Wi-Fi, mobile data. */
    fun connectivityChanged() { node?.networkChanged() }

    fun setLinks(count: Int) {
        if (count == links) return
        links = count
        node?.setLinks(count)
    }

    fun setPaused(paused: Boolean) {
        isPaused = paused
        node?.setMode(if (paused) Mode.PAUSED else Mode.AUTO)
    }

    /** Android tells of each only once, so it's kept for the node, too. */
    fun found(instance: String, tags: String, hosts: List<String>, port: Int) = tell { it.found(instance, tags, hosts, port) }

    // endregion

    // region Devices

    /** An old Mac has let this phone into its network; see [Node.expect]. */
    fun expect(key: Id, net: Id, name: String, hosts: List<String>, port: Int) {
        synchronized(this) { left -= "$net" }
        tell { it.expect(key, net, name, hosts, port) }
    }

    fun switch(id: String, on: Boolean) { Id.parse(id)?.let { key -> tell { it.switch(key, on) } } }

    fun join(invite: String, separate: Boolean?, net: String? = null) {
        // It may well be one of those.
        synchronized(this) { left.clear() }
        tell { it.join(invite, separate, Id.parse(net)) }
    }
    fun answer(yes: Boolean) { node?.answer(yes) }
    fun cancelJoin() { node?.cancelJoin() }

    /** Null if that worked. Devices of networks we are out of just leave the list. */
    suspend fun remove(ids: Set<String>): Refused? {
        val lost = _devices.value.filter { it.id in ids && it.device.lost != null }.map { it.id }.toSet()
        forget { it.id in lost }
        val keys = (ids - lost).mapNotNull(Id::parse).toSet()
        return if (keys.isEmpty()) null else (node ?: return Refused.KEY_FAILED).remove(keys)
    }

    /**
     * Out of the network, or not to go there any more if it's still on its way. Also if the node isn't there yet: it would find that
     * device among those it's to call.
     */
    fun drop(id: String) {
        Id.parse(id)?.let { key -> tell { node -> scope.launch(start = CoroutineStart.UNDISPATCHED) { node.remove(setOf(key)) } } }
    }

    /** Who was removed from which of our networks. */
    val removed: Map<Id, Set<Id>> get() = node?.state?.value?.removed.orEmpty()

    /** "These are mine." Null if that worked. */
    suspend fun adopt(ids: Set<String>): Refused? = (node ?: return Refused.KEY_FAILED).adopt(ids.mapNotNull(Id::parse).toSet())

    suspend fun leave(net: String): Refused? {
        val node = node ?: return Refused.KEY_FAILED
        synchronized(this) { left += net }
        return node.leave(Id.parse(net)).also { if (it == Refused.KEY_FAILED) synchronized(this) { left -= net } }
    }

    fun startOver() {
        synchronized(this) { left += _devices.value.flatMap { it.device.nets } }
        forget { it.lost != null }
        tell { it.startOver() }
    }

    @Synchronized
    private fun forget(condition: (NetDevice) -> Boolean) {
        val devices = _devices.value.filterNot { condition(it.device) }
        if (devices.size == _devices.value.size) return
        _devices.value = devices
        memory.devices = devices.map { it.device }
        onChange()
    }

    // endregion

    // region Copies

    /** What the networks still have to get. The node keeps a copy for whoever comes within two minutes. */
    val outbox = Outbox(
        ID, memory.copyAt, clock, ::transmit, pausedThere = { false }, onHandled = { memory.copyAt = it }, isKept = true,
    )
    /** The copy converted last: it may be asked for again. */
    private var converted: Pair<String, NetClip?>? = null

    /** False if other devices couldn't show it. An image may take a moment. */
    fun canSend(clip: Clip): Boolean = netClip(clip) != null

    private fun netClip(clip: Clip): NetClip? {
        if (clip.kind != ClipKind.IMAGE || isPlainImage(clip.header.mime)) return clip.toNet()
        converted?.takeIf { it.first == clip.id }?.let { return it.second }
        val image = convert(clip.content)?.let { (mime, content) -> NetClip.image(mime, content, clip.header.sensitive) }
            ?.let { NetClip(it.header.copy(id = clip.id, createdAt = clip.header.createdAt), it.content) }
            ?.takeIf { it.content.size <= com.syncliko.network.Protocol.MAX_CLIP_SIZE }
        return image.also { converted = clip.id to it }
    }

    private fun transmit(clip: Clip): Boolean {
        val node = node ?: return false
        val out = netClip(clip) ?: return false
        scope.launch(start = CoroutineStart.UNDISPATCHED) { node.copy(out) }
        return true
    }

    /** Only for these: servers don't get copies by themselves. Returns how many got it. */
    suspend fun sendTo(ids: Set<String>, clip: Clip): Int {
        val out = netClip(clip) ?: return 0
        return node?.copy(out, ids.mapNotNull(Id::parse).toSet()) ?: 0
    }

    /** The user deleted these copies, or paused syncing (null): whoever hasn't got them doesn't get them any more. */
    fun forgetCopies(ids: Set<String>?) { node?.forgetCopies(ids) }

    /** The answer to a server that asks for the clipboard. */
    fun give(id: String, yes: Boolean) { Id.parse(id)?.let { node?.give(it, yes) } }

    /** What it would get now. */
    suspend fun current(): Clip? = node?.current()?.toApp()

    // endregion

    // region Files

    fun sendFiles(id: String, sources: List<FileSource>) {
        val key = Id.parse(id) ?: return sources.forEach { it.close() }
        tell { node -> scope.launch(start = CoroutineStart.UNDISPATCHED) { sources.forEach { node.sendFile(key, Source(it)) } } }
    }

    fun cancelFile(id: String) { node?.cancelFile(id) }
    fun allowFile(id: String) { node?.allowFile(id) }

    private class Source(private val file: FileSource) : NetFileSource {
        private val version = file.version()
        override val name get() = file.name
        override val mime get() = file.mime
        override val size get() = file.size
        override fun read(position: Long, buffer: ByteArray, length: Int): Int {
            // Half of one version and half of another is neither.
            if (file.version() != version) throw IOException("the file changed while it was being sent")
            return file.read(position, buffer, 0, length)
        }
        override fun close() = file.close()
    }

    private class Sinks(private val sinks: OldFileSinks) : FileSinks {
        override fun freeBytes() = maxOf(0, sinks.freeBytes() - FileTransfers.SPARE_BYTES)
        override fun create(name: String, mime: String, size: Long?): FileSink {
            val sink = sinks.create(FileOffer("", mime, name, size))
            return object : FileSink {
                override fun write(data: ByteArray) = sink.write(data)
                override fun commit() = sink.commit()
                override fun discard() = sink.discard()
            }
        }
    }

    // endregion

    companion object {
        /** Stands for all networks where the router asks who brought something. No Mac has such an id. */
        const val ID = "network"
        /** For a device to answer before it counts as away. */
        const val SEARCH_MS = 5_000L
    }
}

private fun Clip.toNet(): NetClip {
    val made = when (kind) {
        ClipKind.IMAGE -> NetClip.image(header.mime, content, header.sensitive)
        else -> NetClip.text(text.orEmpty(), header.sensitive)
    }
    return NetClip(made.header.copy(id = id, createdAt = header.createdAt), made.content)
}

/** Null for a kind of content that this version doesn't know. */
fun NetClip.toApp(): Clip? {
    val kind = when (header.kind) {
        "text" -> ClipKind.TEXT
        "url" -> ClipKind.URL
        "image" -> ClipKind.IMAGE
        else -> return null
    }
    // It becomes the name of a file. The ids of others may have an underscore, or worse.
    val id = header.id.takeIf(ClipAssembler.ID_PATTERN::matches) ?: header.id.encodeToByteArray().sha256Hex()
    return Clip(ClipHeader(header.createdAt, id, kind, header.mime, header.origin, header.sensitive, content.sha256Hex(), content.size), content)
}
