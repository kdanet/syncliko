package com.syncliko.android.sync

import android.content.BroadcastReceiver
import android.content.ClipDescription
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.service.quicksettings.TileService
import android.text.format.DateUtils
import android.util.Log
import androidx.core.content.ContextCompat
import com.syncliko.android.BuildConfig
import com.syncliko.android.R
import com.syncliko.android.capture.CaptureEngine
import com.syncliko.android.capture.ClipboardTileService
import com.syncliko.android.capture.CopyAccessibilityService
import com.syncliko.android.core.ClipContent
import com.syncliko.android.core.ClipboardBridge
import com.syncliko.android.core.HistoryItem
import com.syncliko.android.core.HistoryStore
import com.syncliko.android.core.KeystoreIdentity
import com.syncliko.android.core.LocalNetwork
import com.syncliko.android.core.NetDevice
import com.syncliko.android.core.NetworkIdentity
import com.syncliko.android.core.PairedMac
import com.syncliko.android.core.Store
import com.syncliko.android.core.adding
import com.syncliko.android.core.confirmed
import com.syncliko.android.core.paired
import com.syncliko.android.core.plainImage
import com.syncliko.android.files.FileCenter
import com.syncliko.network.Event
import com.syncliko.network.Id
import com.syncliko.network.Invite
import com.syncliko.network.Link
import com.syncliko.network.Node
import com.syncliko.network.PairError
import com.syncliko.network.Refused
import com.syncliko.protocol.Clip
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.Hello
import com.syncliko.protocol.PairingCode
import com.syncliko.protocol.PairingInvite
import com.syncliko.protocol.Platform
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.protocol.toHex
import com.syncliko.transport.FileSource
import com.syncliko.transport.HostPort
import com.syncliko.transport.MacTarget
import com.syncliko.transport.PairFailure
import com.syncliko.transport.PairOutcome
import com.syncliko.transport.SyncClient
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.plus
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.concurrent.ConcurrentHashMap

sealed interface PairingState {
    data object Idle : PairingState
    data object Connecting : PairingState
    /** By protocol 1: compare the codes and confirm on the Mac. */
    data class AwaitingConfirmation(val macName: String, val code: String) : PairingState
    /** The computer has no devices yet: with which of ours does it share the clipboard? */
    data class Choosing(val name: String, val circles: List<Circle>, /** A server. */ val limited: Boolean) : PairingState
    /** Is it the same code on the other screen? */
    data class Comparing(
        val name: String,
        val code: String,
        /** So many will share the clipboard. */
        val devices: Int,
        /** This phone adds the other one, not the other way round. */
        val adds: Boolean,
        /** A server: it gets only what is sent to it. */
        val limited: Boolean,
        /** It stays apart from the devices this phone has already. */
        val apart: Boolean,
    ) : PairingState
    /** Yes here, and now the other side has to say it. */
    data class Confirming(val name: String, val code: String) : PairingState
    data class Failed(val reason: String) : PairingState
}

/** Devices that share the clipboard with this phone and each other. */
data class Circle(val net: String, val names: List<String>)

/** The user is about to pair another device, or [replacing] once more. */
data class AddingDevice(val replacing: DeviceState?)

/** A pairing link from outside the app. */
sealed interface PendingInvite {
    /** Of a Mac with 0.5 or older, or for this phone if it had that. */
    data class Old(val invite: PairingInvite) : PendingInvite
    /** [known]: the device it's from, if it's one of ours. */
    data class New(val url: String, val known: String?) : PendingInvite
}

/** The Syncliko cobalt, for notifications. */
const val BRAND_COLOR = 0xFF2D4DF2.toInt()

/**
 * App-wide sync logic: everything the devices have in common. Macs with Syncliko 0.5 and older each have a [MacLink]; everybody else
 * is in a network with this phone, which is up to the [NetworkLink]. One instance, owned by [com.syncliko.android.SynclikoApp].
 */
class Controller(private val context: Context) {
    /** Nothing here may take the app down: it would restart, fail the same way and crash again. */
    private val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.Default + CoroutineExceptionHandler { _, e -> Log.e(TAG, "unexpected failure", e) },
    )
    private val main = Handler(Looper.getMainLooper())
    val store = Store(context)
    val clipboard = ClipboardBridge(context, store.deviceId)
    private val historyStore = HistoryStore(context)
    private val hello get() = Hello(
        BuildConfig.VERSION_NAME, store.deviceId, store.deviceName, paused = store.syncPaused.takeIf { it }, platform = Platform.ANDROID,
    )
    private val nsd = NsdDiscovery(context, isWanted = { id -> active.any { it.id == id } }, onFound = ::onFound, onNetwork = { instance, tags, hosts, port -> onMain { network.found(instance, tags, hosts, port) } })

    /** For the old Macs. The key for networks belongs to [network]. */
    private val identity = KeystoreIdentity()

    /** Short wake lock while data arrives, so a large clip isn't cut off by the CPU suspending. */
    private val receiveLock = context.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Syncliko:receive").apply { setReferenceCounted(false) }

    /** The Macs connected the old way. */
    private val _macs = MutableStateFlow(store.macs.map(::MacState))
    private val _devices = MutableStateFlow(allDevices(_macs.value, store.devices.map(::NetState), isSearching = false))
    /** All devices of the user: the old Macs in the order they were paired, then the others. */
    val devices: StateFlow<List<DeviceState>> = _devices.asStateFlow()
    /** Those that are switched on: only these keep the app busy. */
    val active: List<DeviceState> get() = _devices.value.filter { it.enabled }

    /** One per old Mac, by its id. Changed on the main thread only. */
    @Volatile private var links: Map<String, MacLink> = emptyMap()
    /** Those that may be connected. */
    private val activeLinks: List<MacLink> get() = _macs.value.filter { it.mac.enabled && !it.mac.needsPairing }.mapNotNull { links[it.id] }
    /** Ids of Macs that have moved to their network, and what they are called there. */
    private val moved = ConcurrentHashMap<String, String>()
    /** Old Macs the user has paired just now, whatever was before. */
    private val justPaired = HashSet<String>()

    private val _phoneKeyBroken = MutableStateFlow(false)
    /** Android can't read this phone's key any more, so nothing can be connected. */
    val phoneKeyBroken: StateFlow<Boolean> = _phoneKeyBroken.asStateFlow()

    private val power = context.getSystemService(PowerManager::class.java)

    /** Disconnected on purpose because the screen is off (see [onScreenOff]). */
    private val _dozing = MutableStateFlow(false)
    val dozing: StateFlow<Boolean> = _dozing.asStateFlow()
    private var doze: Job? = null

    private val _hostedByAccessibility = MutableStateFlow(false)
    /** True while the accessibility service, not the foreground service, keeps sync running. */
    val hostedByAccessibility: StateFlow<Boolean> = _hostedByAccessibility.asStateFlow()

    private val _history = MutableStateFlow<List<HistoryItem>>(emptyList())
    val history: StateFlow<List<HistoryItem>> = _history.asStateFlow()

    private val _pairing = MutableStateFlow<PairingState>(PairingState.Idle)
    val pairing: StateFlow<PairingState> = _pairing.asStateFlow()

    private val _adding = MutableStateFlow<AddingDevice?>(null)
    /** Set while the screen for pairing one more device is open. */
    val adding: StateFlow<AddingDevice?> = _adding.asStateFlow()

    /** A pairing link from outside the app (browser, camera) waiting for the user's OK. */
    private val _pendingInvite = MutableStateFlow<PendingInvite?>(null)
    val pendingInvite: StateFlow<PendingInvite?> = _pendingInvite.asStateFlow()

    private val _asking = MutableStateFlow<List<Asking>>(emptyList())
    /** Servers that ask for the clipboard. */
    val asking: StateFlow<List<Asking>> = _asking.asStateFlow()

    private val _notices = MutableSharedFlow<String>(extraBufferCapacity = 8)
    /** Something the user should know, but only if the app is open. */
    val notices: SharedFlow<String> = _notices.asSharedFlow()

    private val _paused = MutableStateFlow(store.syncPaused)
    val paused: StateFlow<Boolean> = _paused.asStateFlow()

    private val _autoCapture = MutableStateFlow(store.autoCapture)
    val autoCapture: StateFlow<Boolean> = _autoCapture.asStateFlow()

    private val _hideSecrets = MutableStateFlow(store.hideSecrets)
    val hideSecrets: StateFlow<Boolean> = _hideSecrets.asStateFlow()

    private val _dynamicColor = MutableStateFlow(store.dynamicColor)
    val dynamicColor: StateFlow<Boolean> = _dynamicColor.asStateFlow()

    val files = FileCenter(context, scope, _devices, _paused)

    private val network = NetworkLink(
        NetworkIdentity(),
        Node.Config(store.deviceName, "android", BuildConfig.VERSION_NAME, images = listOf("image/heic", "image/webp", "image/gif")),
        store.network,
        store,
        files.sinks,
        scope,
        SystemClock::elapsedRealtime,
        onFrame = ::stayAwake,
        convert = ::plainImage,
        log = { Log.i("SynclikoNetwork", it) },
        onChange = { onMain(::onNetworkChanged) },
        onEvent = ::onNetworkEvent,
    )
    private val alerts = NetworkAlerts(context)

    /**
     * One thread for every decision about clips, whichever device or app they come from: [router], every [Outbox] and writing
     * a received clip to the clipboard. Two devices sending at the same moment would otherwise get in each other's way.
     */
    @OptIn(ExperimentalCoroutinesApi::class)
    private val clipThread = Dispatchers.IO.limitedParallelism(1)
    private val router = ClipRouter(store.deviceId, SystemClock::elapsedRealtime)

    val capture = CaptureEngine(
        context,
        isEnabled = { _autoCapture.value && !_paused.value && active.isNotEmpty() },
        snapshot = { clipboard.snapshot() },
        isNewCopy = ::isNewCopy,
        convert = { (clipboard.read(it) as? ClipContent.Ready)?.clip },
        onCaptured = { clip, copiedAt -> scope.launch(clipThread) { send(clip, force = false, copiedAt = copiedAt) } },
    )

    /** One thread for everything that touches the history files, so writes land in order. */
    @OptIn(ExperimentalCoroutinesApi::class)
    private val historyThread = Dispatchers.IO.limitedParallelism(1)
    /** Clips just deleted or cleared; their contents are kept until the chance to undo is over. */
    @Volatile private var removed: List<HistoryItem> = emptyList()
    private var forgetRemoved: Job? = null

    private var pairingJob: Job? = null
    /** Id of the Mac being paired. Its old connection, if any, would only get in the way. */
    private var pairingWith: String? = null
    /** The invite of the network this phone is about to join. */
    private var joining: Invite? = null

    /** When a server may take the clipboard without asking again. */
    private val givenUntil = HashMap<String, Long>()
    /** Devices whose clock the user has been told about: once is enough. */
    private val wrongClocks = ConcurrentHashMap.newKeySet<String>()

    init {
        files.cancelNetFile = network::cancelFile
        files.allowNetFile = network::allowFile
        network.setPaused(_paused.value)
        updateLinks()
        // Screen on/off drives the connection (see onScreenOff). Registered here, not in SyncService,
        // because sync may run without that service.
        ContextCompat.registerReceiver(
            context,
            object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    if (intent.action == Intent.ACTION_SCREEN_OFF) onScreenOff() else onUserPresent()
                    if (intent.action == Intent.ACTION_USER_PRESENT) capture.onUnlocked()
                }
            },
            IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_USER_PRESENT)
            },
            ContextCompat.RECEIVER_NOT_EXPORTED,
        )
        scope.launch {
            val alerts = ProblemAlerts(context)
            combine(_devices, _hostedByAccessibility, _phoneKeyBroken, ::Triple).collect { (devices, hosted, keyBroken) ->
                alerts.update(devices, hasStatusNotification = !hosted, keyBroken)
            }
        }
        // Files need the foreground service even where the accessibility service keeps the app alive. It stops by itself.
        scope.launch { files.busy.map { it.isNotEmpty() }.distinctUntilChanged().collect { if (it) ensureRunning() } }
        scope.launch {
            _devices.map { all -> all.map { Triple(it.label, it.enabled, it.isConnected) } }.distinctUntilChanged().drop(1).collect {
                runCatching { TileService.requestListeningState(context, ComponentName(context, ClipboardTileService::class.java)) }
            }
        }
        context.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network): Unit = onMain {
                if (_dozing.value) return@onMain
                // A new default network: the old sockets may be bound to a network that's gone.
                ensureAlive(staleMs = 0)
                this@Controller.network.connectivityChanged()
                searchForAWhile()
            }

            override fun onLost(network: Network): Unit = onMain {
                if (_dozing.value) return@onMain
                activeLinks.forEach { it.client.dropConnection("network lost") }
                this@Controller.network.connectivityChanged()
            }

            /** Every connection costs keepalives, and on mobile data one computer is enough to bring the copies of all. */
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities): Unit = onMain {
                this@Controller.network.setLinks(if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) 1 else 3)
            }
        })
        scope.launch(historyThread) {
            val saved = historyStore.load()
            _history.update { new -> new + saved.filter { old -> new.none { it.header.sha256 == old.header.sha256 } } }
        }
    }

    /** Short, human-comparable form of what the others know this phone by. */
    val phoneFingerprint: String
        get() = when {
            _macs.value.isNotEmpty() -> runCatching { identity.fingerprint }.getOrNull()
            else -> Id.parse(store.ownKey)?.bytes
        }?.toHex()?.take(16)?.chunked(4)?.joinToString(" ") ?: "—"

    private fun stayAwake() { runCatching { receiveLock.acquire(10_000) } }

    // region Devices

    fun device(id: String): DeviceState? = _devices.value.run { firstOrNull { it.id == id } ?: moved[id]?.let { new -> firstOrNull { it.id == new } } }

    @Synchronized
    private fun showDevices() { _devices.value = network.with(_macs.value) }

    /** Every change to the old Macs goes through here, from any thread, so what's saved is always what's shown. */
    @Synchronized
    private fun changeMacs(change: (List<MacState>) -> List<MacState>) {
        val before = _macs.value
        val after = change(before)
        _macs.value = after
        showDevices()
        val macs = after.map { it.mac }
        if (macs != before.map { it.mac }) store.macs = macs
    }

    private fun changeMac(id: String, change: (MacState) -> MacState) = changeMacs { macs -> macs.map { if (it.id == id) change(it) else it } }

    private fun macState(id: String): MacState? = _macs.value.firstOrNull { it.id == id }

    /** Opens a link for every new Mac and closes those of Macs that are gone, or have moved to their network. */
    private fun updateLinks() {
        val old = links
        links = _macs.value.associate { it.id to (old[it.id] ?: link(it.mac)) }
        for (link in old.values.filter { it.id !in links }) {
            val new = moved[link.id]
            files.remove(link.id, movedOn = if (new == null) null else { sources -> onMain { network.sendFiles(new, sources) } })
            link.close()
            nsd.forget(link.id)
        }
    }

    private fun link(mac: PairedMac): MacLink {
        val client = SyncClient(
            identity,
            hello.copy(netKey = network.netKey),
            scope,
            discover = { listOfNotNull(nsd.address(mac.id)) },
            clock = SystemClock::elapsedRealtime,
            onFrame = ::stayAwake,
            fileSinks = files.sinks,
            isAnotherMac = { presented -> _macs.value.any { it.id != mac.id && it.mac.target.fingerprint.contentEquals(presented) } },
        )
        val outbox = Outbox(
            mac.id,
            mac.handledCopyAt,
            SystemClock::elapsedRealtime,
            transmit = client::send,
            pausedThere = { (client.state.value as? SyncClient.State.Connected)?.peer?.paused == true },
            onHandled = { copiedAt -> changeMac(mac.id) { it.copy(mac = it.mac.copy(handledCopyAt = copiedAt)) } },
        )
        return MacLink(mac.id, client, outbox, scope + SupervisorJob(scope.coroutineContext.job) + clipThread).also(::observe)
    }

    private fun observe(link: MacLink) {
        val client = link.client
        client.files?.let { files.add(link.id, it) }
        link.onEach(client.state) { onState(link, it) }
        link.onEach(client.clips) { received(it, link) }
        link.onEach(client.undelivered) {
            link.outbox.returned(it)
            flush(link) // it may be connected again already
        }
        link.onEach(client.delivered) { id -> delivered(id, link.outbox.acknowledged(id), link) }
        link.onEach(client.latestRequests) { flush(link) }
        link.onEach(client.endpoints) { reported ->
            // Keep what the Mac reports plus anything we learned elsewhere.
            changeAddresses(link) { known -> (reported + known).distinctBy { it.host to it.port }.take(SyncClient.MAX_ENDPOINTS) }
        }
        link.onEach(client.foreignEndpoints) { foreign ->
            Log.i(TAG, "$foreign belongs to another Mac now")
            changeAddresses(link) { known -> known.filterNot { it.host == foreign.host && it.port == foreign.port } }
            nsd.forget(link.id, foreign)
        }
    }

    private fun changeAddresses(link: MacLink, change: (List<HostPort>) -> List<HostPort>) =
        changeMac(link.id) { it.copy(mac = it.mac.copy(target = it.mac.target.copy(endpoints = change(it.mac.target.endpoints)))) }

    private fun onState(link: MacLink, state: SyncClient.State) {
        val wasConnected = macState(link.id)?.connection is SyncClient.State.Connected
        if (state is SyncClient.State.Connected && !wasConnected) link.outbox.connected()
        changeMac(link.id) { old ->
            when (state) {
                is SyncClient.State.Connected -> {
                    val name = state.peer.deviceName.ifBlank { old.mac.name }
                    old.copy(mac = old.mac.copy(target = old.mac.target.copy(name = name), netKey = state.peer.promise()?.key?.toString() ?: old.mac.netKey), connection = state, problem = ConnectionProblem.NONE)
                }
                is SyncClient.State.Waiting -> old.copy(
                    connection = state,
                    problem = when (state.problem) {
                        com.syncliko.transport.ConnectionProblem.MAC_FORGOT_PHONE -> ConnectionProblem.FORGOT_PHONE
                        com.syncliko.transport.ConnectionProblem.MAC_IDENTITY_CHANGED -> ConnectionProblem.IDENTITY_CHANGED
                        null -> ConnectionProblem.NONE
                    },
                )
                else -> old.copy(connection = state)
            }
        }
        if (state is SyncClient.State.Connected) {
            flush(link)
            onMain { follow(link.id, state) }
        }
        onMain(::updateDiscovery)
    }

    /**
     * A Mac with 0.6 has let this phone into its network and says so over the old connection, which both trust. The phone goes there,
     * and keeps the old way until it has arrived ([onNetworkChanged]).
     */
    private fun follow(id: String, state: SyncClient.State.Connected) {
        // Switched off in the meantime, it stays off. It says so again once it's back.
        val mac = macState(id)?.mac?.takeIf { it.enabled } ?: return
        val promise = state.peer.promise() ?: return
        val hosts = (listOf(state.endpoint.host) + mac.target.endpoints.map { it.host }).distinct()
        network.expect(promise.key, promise.net, mac.name, hosts, promise.port)
        // It may be connected there already, or have been removed. Then the node has nothing new to tell.
        onNetworkChanged()
    }

    /** What the node knows has changed: who is there, and who belongs to us. */
    private fun onNetworkChanged() {
        val connected = network.devices.value.filter { it.link != Link.AWAY }.mapTo(HashSet()) { it.id }
        val arrived = _macs.value.filter { it.mac.netKey in connected }
        arrived.forEach { hasMoved(it.mac, checkNotNull(it.mac.netKey)) }
        if (arrived.isNotEmpty()) {
            val gone = arrived.mapTo(HashSet()) { it.id }
            // With this the Mac's old certificate is forgotten, too. It would let a device back in that was removed from the network.
            changeMacs { macs -> macs.filterNot { it.id in gone } }
            updateLinks()
        } else {
            showDevices()
        }
        // Another device removed it. The old connection would let it stay all the same.
        for (mac in _macs.value.filter { it.id !in justPaired && it.isRemoved(network.removed) }) {
            Log.i(TAG, "${mac.mac.name} was removed from its network")
            _notices.tryEmit(context.getString(R.string.removed_elsewhere, mac.mac.name))
            dropMac(mac.id)
        }
        _asking.update { list -> list.filter { (it.id in connected).also { isThere -> if (!isThere) alerts.answered(it.id) } } }
        updateDiscovery()
        if (network.hasConnection) scope.launch(clipThread) { network.outbox.flush() }
        if (active.isEmpty() && syncing) stopIfAllOff()
    }

    /** From now on this Mac is reached through its network. What belongs to it goes along. */
    private fun hasMoved(mac: PairedMac, key: String) {
        Log.i(TAG, "${mac.name} is in its network now")
        moved[mac.id] = key
        if (store.lastFileMac == mac.id) store.lastFileMac = key
        val outbox = links[mac.id]?.outbox
        scope.launch(clipThread) {
            if (mac.handledCopyAt > store.copyAt) network.outbox.handled(mac.handledCopyAt)
            outbox?.moveTo(network.outbox)
        }
    }

    /** Switches syncing with one device on or off; the others go on. */
    fun setEnabled(id: String, enabled: Boolean): Unit = onMain {
        val device = device(id)?.takeIf { it.enabled != enabled } ?: return@onMain
        val link = links[device.id]
        if (link == null) network.switch(device.id, enabled) else {
            // On its way to the network, it's switched there, too.
            macState(device.id)?.mac?.netKey?.let { network.switch(it, enabled) }
            changeMac(device.id) { MacState(it.mac.copy(enabled = enabled)) }
        }
        if (enabled) {
            Watchdog.schedule(context)
            ensureRunning()
            startSync()
            searchForAWhile()
        } else {
            link?.client?.stop()
            if (link != null) scope.launch(clipThread) { link.outbox.drop { true } }
            stopIfAllOff()
        }
    }

    /** Takes a Mac that is connected the old way off the list. If it was about to move to its network, it's out there as well. */
    fun unpair(id: String): Unit = onMain {
        dropMac(id)?.netKey?.let(network::drop)
        if (_devices.value.isEmpty()) scope.launch(clipThread) { router.reset(emptyList()) }
        stopIfAllOff()
    }

    private fun dropMac(id: String): PairedMac? {
        val mac = macState(id)?.mac ?: return null
        // What was meant for one Mac must not reach the next one.
        store.unpairedCopyAt = maxOf(store.unpairedCopyAt, mac.handledCopyAt)
        changeMacs { macs -> macs.filterNot { it.id == id } }
        updateLinks()
        return mac
    }

    /**
     * Removes devices from the networks they share with this phone. [onResult] gets why it didn't work, or null and the names of
     * those that still have to hear of it: until then they go on trusting the removed ones.
     */
    fun remove(ids: Set<String>, onResult: (Refused?, List<String>) -> Unit) {
        scope.launch(Dispatchers.Main) {
            val refused = network.remove(ids)
            if (refused == null) {
                dropMacsAmong(ids)
                // The news travels for a moment.
                delay(1_000)
            }
            onResult(refused, _devices.value.filter { it.net?.informed == false && it.net.device.lost == null && !it.limited && it.enabled }.map { it.label })
        }
    }

    /** Whoever leaves the list by the key it has in a network must not stay by its old pairing: it would come back that way. */
    private fun dropMacsAmong(keys: Set<String>) = _macs.value.filter { it.mac.netKey in keys }.forEach { dropMac(it.id) }

    /** "These are mine": devices that dropped out with the one that had added them. */
    fun adopt(id: String, onResult: (Refused?) -> Unit) {
        scope.launch(Dispatchers.Main) {
            val refused = network.adopt(setOf(id))
            onResult(refused)
            if (refused != null || syncing) return@launch
            // There was nobody left to sync with until now.
            withTimeoutOrNull(1_000) { _devices.first { all -> all.any { it.enabled } } }
            ensureRunning()
            startSync()
        }
    }

    /** "Are these yours?" */
    val orphans: StateFlow<List<NetDevice>> get() = network.orphans

    /** The networks this phone is in with others. */
    val circles: List<Circle> get() {
        val devices = _devices.value.filter { it.net != null && it.net.device.lost == null }
        return devices.flatMap { it.net!!.device.nets }.distinct().map { net -> Circle(net, devices.filter { net in it.net!!.device.nets }.map { it.label }) }
    }

    fun leave(circle: Circle, onResult: (Refused?) -> Unit) {
        scope.launch(Dispatchers.Main) {
            val members = network.devices.value.filter { circle.net in it.device.nets }.mapTo(HashSet()) { it.id }
            val refused = network.leave(circle.net)
            if (refused != Refused.KEY_FAILED) dropMacsAmong(members)
            onResult(refused)
        }
    }

    /**
     * Forgets every device without telling anybody: the way out if somebody else controls one of them. The old Macs, too: through one of
     * them this phone would be back in its network at once.
     */
    fun startOver(): Unit = onMain {
        _macs.value.forEach { dropMac(it.id) }
        network.startOver()
        stopIfAllOff()
    }

    private fun stopIfAllOff() {
        if (active.isNotEmpty()) return updateDiscovery()
        stopSync()
        context.stopService(SyncService.intent(context))
    }

    // endregion

    // region Lifecycle
    // Everything here runs on the main thread, one step at a time: screen, network, service and pairing events come
    // from all sides, and "the screen went on while we were closing the connection" must have one outcome.

    private fun onMain(action: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) action() else main.post(action)
    }

    /**
     * Who keeps our process alive while the screen is on. The system binds an enabled accessibility
     * service with BIND_FOREGROUND_SERVICE_WHILE_AWAKE, which is exactly the lifetime the connection
     * needs now that it sleeps with the screen ([onScreenOff]). So with the accessibility service
     * running there's no foreground service and no notification. Without it (Pro-only or manual
     * mode, or One UI put the service to sleep) the foreground service takes over.
     */
    val accessibilityHosted: Boolean get() = CopyAccessibilityService.instance != null

    /**
     * Whether [SyncService] has something to do. Files need it in any case: they go on with the screen off, when the
     * accessibility service doesn't keep us alive, and its notification shows how far they are.
     */
    val needsService: Boolean get() = !accessibilityHosted || files.isBusy

    /** Keeps sync running if there's a device to sync with: directly under the accessibility service, else via [SyncService]. */
    fun ensureRunning(): Unit = onMain {
        if (active.isEmpty()) return@onMain
        _hostedByAccessibility.value = accessibilityHosted
        if (accessibilityHosted) startSync()
        // If it's still running, it notices by itself that it isn't needed. Stopped from here, it might be starting right now,
        // and Android would take the app down for that.
        if (!needsService) return@onMain
        // Android 12+ refuses FGS starts from the background unless the app is exempt from battery
        // optimization (Syncliko asks for that); otherwise the watchdog and the next foreground entry
        // point (app open, tile, share) retry.
        runCatching { ContextCompat.startForegroundService(context, SyncService.intent(context)) }
            .onFailure { Log.w(TAG, "can't start sync service now: ${it.message}") }
    }

    /** The accessibility service connected or went away: switch who hosts sync. */
    fun onAccessibilityChanged() {
        Log.i(TAG, "accessibility service ${if (accessibilityHosted) "connected: running without a foreground service" else "gone: foreground service takes over"}")
        ensureRunning()
    }

    /** [SyncService] stopped. Sync goes on if the accessibility service hosts it. */
    fun onServiceStopped() {
        if (!accessibilityHosted) stopSync()
    }

    /** Between [startSync] and [stopSync]. */
    private var syncing = false

    /** Idempotent: safe to call from every service start. */
    fun startSync(): Unit = onMain {
        if (active.isEmpty()) return@onMain
        syncing = true
        capture.start()
        val isScreenOn = power.isInteractive
        // Started with the screen off (boot, watchdog, service restart): connect when the screen comes on.
        // Not in the middle of a file, though: that's what the service was started for.
        if (!isScreenOn && !files.isBusy) {
            _dozing.value = true
            return@onMain
        }
        _dozing.value = false
        if (isScreenOn) doze?.cancel() else if (doze?.isActive != true) onScreenOff()
        updateDiscovery()
        network.start()
        if (needsOldKey && !identity.isLoaded || !network.isOpen) loadKeys()
        connectMacs()
    }

    private fun connectMacs() {
        if (syncing && !_dozing.value && identity.isLoaded) for (state in _macs.value) {
            if (state.mac.enabled && state.id != pairingWith && !state.mac.needsPairing) links[state.id]?.client?.start(state.mac.target)
        }
    }

    private val needsOldKey: Boolean get() = _macs.value.any { it.mac.enabled }

    /** Reads the phone's keys, which may take a moment or fail, and carries on with [startSync]. */
    private fun loadKeys() {
        if (identityJob?.isActive == true) return
        main.removeCallbacks(retryStart)
        identityJob = scope.launch(Dispatchers.Main) {
            // One may work while the other doesn't, and it has its own devices. The old Macs don't wait for the new key, which may have to be
            // made first: they are told of it once it's there.
            val oldFailure = if (needsOldKey) withContext(Dispatchers.IO) { runCatching { identity.load() }.exceptionOrNull() } else null
            connectMacs()
            val netFailure = runCatching { network.open() }.exceptionOrNull()
            if (netFailure is CancellationException) throw netFailure
            links.values.forEach { it.client.setNetKey(network.netKey) }
            identityJob = null
            val failure = oldFailure ?: netFailure
            // As long as nobody is in a network with this phone, that key is only for the future.
            if (oldFailure == null && (netFailure == null || network.devices.value.isEmpty())) {
                keystoreFailingSince = 0
                _phoneKeyBroken.value = false
            }
            if (failure == null) {
                keystoreRetryMs = KEYSTORE_RETRY_MS
                startSync()
                return@launch
            }
            Log.w(TAG, "Keystore unavailable, trying again in $keystoreRetryMs ms", failure)
            if (oldFailure != null || network.devices.value.isNotEmpty()) keyFailed()
            main.postDelayed(retryStart, keystoreRetryMs)
            keystoreRetryMs = (keystoreRetryMs * 2).coerceAtMost(KEYSTORE_MAX_RETRY_MS)
        }
    }

    private fun keyFailed() {
        val now = SystemClock.elapsedRealtime()
        if (keystoreFailingSince == 0L) keystoreFailingSince = now
        // It isn't going to pass: say so instead of "Connecting…" forever. Pairing makes a new key.
        if (now - keystoreFailingSince >= KEYSTORE_GIVE_UP_MS) _phoneKeyBroken.value = true
    }

    private var identityJob: Job? = null
    private val retryStart = Runnable { startSync() }
    private var keystoreRetryMs = KEYSTORE_RETRY_MS
    /** When reading the key failed first, 0 if it didn't. */
    private var keystoreFailingSince = 0L

    fun stopSync(): Unit = onMain {
        syncing = false
        doze?.cancel()
        main.removeCallbacks(retryStart)
        identityJob?.cancel()
        identityJob = null
        links.values.forEach { it.client.stop() }
        network.stop()
        updateDiscovery()
        capture.stop()
    }

    fun reconnectNow(): Unit = onMain {
        if (_dozing.value || active.isEmpty()) return@onMain
        startSync()
        searchForAWhile()
    }

    /** Screen turned on / phone unlocked: connect (or verify the connections) before the user needs them. */
    fun onUserPresent(): Unit = onMain {
        if (active.isEmpty()) return@onMain
        doze?.cancel()
        doze = null
        if (_dozing.value) {
            Log.i(TAG, "screen on: reconnecting")
            startSync()
        } else {
            ensureAlive()
        }
        searchForAWhile()
    }

    /** All at once: one that takes long to answer doesn't hold up the others. */
    private fun ensureAlive(staleMs: Long = 60_000) {
        activeLinks.forEach { link -> scope.launch { link.client.ensureAlive(staleMs) } }
        // The node checks what has been silent for a while.
        if (syncing) network.start()
    }

    /**
     * Screen off: nobody copies anything and computer → phone copies are fetched on reconnect (the computer
     * keeps its latest copy for [SynclikoProtocol.LATEST_MAX_AGE_MS]). So after a short grace period
     * we close the connections and stop discovery: no keepalives, no reconnect attempts, no multicast
     * while the phone sleeps. The grace period avoids reconnecting after a brief screen timeout.
     *
     * A file on its way is finished first. It has the same grace period to get a broken connection back.
     */
    fun onScreenOff(): Unit = onMain {
        if (active.isEmpty() || _dozing.value) return@onMain
        doze?.cancel()
        doze = scope.launch(Dispatchers.Main) {
            do {
                files.busy.first { it.isEmpty() }
                delay(SCREEN_OFF_GRACE_MS)
            } while (files.isBusy)
            if (power.isInteractive) return@launch
            Log.i(TAG, "screen off: closing the connections until the screen is back on")
            _dozing.value = true
            links.values.forEach { it.client.stop() }
            network.stop()
            updateDiscovery()
        }
    }

    private var searchUntil = 0L
    private val endSearch = Runnable { updateDiscovery() }

    /** Something happened that may have brought a missing device closer, or the user wants it now. */
    private fun searchForAWhile() {
        searchUntil = SystemClock.elapsedRealtime() + SEARCH_MS
        updateDiscovery()
    }

    /**
     * Looks for the missing devices on the local network: all the time while none is connected, else only for a while. One that
     * stays at the office mustn't cost a day of multicast at home.
     */
    private fun updateDiscovery() {
        main.removeCallbacks(endSearch)
        val left = searchUntil - SystemClock.elapsedRealtime()
        val isConnected = _devices.value.any { it.isConnected && !it.limited }
        // Bonjour only with the local-network permission; otherwise Android 17 shows a picker each time.
        val mayLook = syncing && !_dozing.value && (!isConnected || left > 0) && LocalNetwork.isGranted(context)
        val macs = mayLook && activeLinks.any { !it.isConnected }
        // Phones don't announce themselves. Through one computer the others are reached, too, but a file needs its own.
        val networks = mayLook && _devices.value.any { it.net != null && it.enabled && !it.isConnected && !it.isPhone && it.net.device.lost == null }
        nsd.search(macs, networks)
        if (isConnected && (macs || networks)) main.postDelayed(endSearch, left)
    }

    private fun onFound(id: String) {
        val link = links[id] ?: return
        if (!_dozing.value && !link.isConnected) link.client.reconnectNow()
    }

    fun setPaused(paused: Boolean) {
        store.syncPaused = paused
        _paused.value = paused
        // Paused means paused: a copy still waiting for a device doesn't slip out when it shows up.
        if (paused) scope.launch(clipThread) {
            router.reset(links.values.map { it.outbox } + network.outbox)
            network.forgetCopies(null)
        }
        if (paused) _asking.value.forEach { give(it.id, yes = false) }
        links.values.forEach { it.client.setPaused(paused) }
        onMain { network.setPaused(paused) }
    }

    fun setAutoCapture(enabled: Boolean) {
        store.autoCapture = enabled
        _autoCapture.value = enabled
    }

    fun setHideSecrets(enabled: Boolean) {
        store.hideSecrets = enabled
        _hideSecrets.value = enabled
    }

    fun setDynamicColor(enabled: Boolean) {
        store.dynamicColor = enabled
        _dynamicColor.value = enabled
    }

    // endregion

    // region Pairing

    /** Opens the pairing screen, for one more device or to pair again with [replacing]. Nothing changes until that succeeds. */
    fun startAdding(replacing: DeviceState? = null) {
        _adding.value = AddingDevice(replacing)
    }

    fun stopAdding() {
        _adding.value = null
    }

    /** A link from outside the app: never pair silently, ask the user first. */
    fun offerInvite(url: String) {
        // Android repeats the link that once started the app, for example after an update. It has done its job.
        val new = Invite.parse(url)
        if (new != null) {
            if (store.usedInvite != url) _pendingInvite.value = PendingInvite.New(url, device("${new.key}")?.label)
            return
        }
        val invite = PairingInvite.parse(url) ?: return
        if (macState(invite.deviceId)?.mac?.usedInvite == invite.token.toHex()) return
        _pendingInvite.value = PendingInvite.Old(invite)
    }

    /** The device that pairing with [invite] would remove from the list or give a new identity, if any. */
    fun replacedBy(invite: PairingInvite): DeviceState? = when (val known = macState(invite.deviceId)) {
        null -> _adding.value?.replacing?.let { device(it.id) }
        else -> device(known.id)?.takeUnless { known.mac.target.fingerprint.contentEquals(invite.fingerprint) }
    }

    fun confirmInvite() {
        val pending = _pendingInvite.value ?: return
        _pendingInvite.value = null
        when (pending) {
            is PendingInvite.Old -> pair(pending.invite)
            is PendingInvite.New -> pair(pending.url)
        }
    }

    fun dismissInvite() {
        _pendingInvite.value = null
    }

    /** Pairing the user started in the app (scanner, pasted link). */
    fun pair(url: String) {
        // A terminal breaks a long link into lines, and they are copied with it.
        val text = url.filterNot { it.isWhitespace() }
        Invite.parse(text)?.let { return join(it, text) }
        val invite = PairingInvite.parse(url)
        if (invite == null) {
            _pairing.value = PairingState.Failed(context.getString(R.string.pair_error_not_code))
            return
        }
        pair(invite)
    }

    private fun pair(invite: PairingInvite): Unit = onMain {
        if (pairingJob != null || joining != null) return@onMain
        _pairing.value = PairingState.Connecting
        pairingWith = invite.deviceId
        links[invite.deviceId]?.client?.stop()
        pairingJob = scope.launch(Dispatchers.Main) {
            val outcome = try {
                withContext(Dispatchers.IO) { requestPairing(invite) }
            } catch (e: CancellationException) {
                throw e // cancelPairing has cleaned up
            } catch (e: Exception) {
                Log.w(TAG, "pairing failed", e)
                PairOutcome.Failed(PairFailure.CONNECTION_LOST, e.message)
            }
            ensureActive()
            pairingJob = null
            pairingWith = null
            // With everything switched off nobody else tries to read the key and finds out that it's gone for good.
            if (outcome == null) keyFailed() else keystoreFailingSince = 0
            when (outcome) {
                null -> _pairing.value = PairingState.Failed(context.getString(R.string.pair_error_key))
                is PairOutcome.Paired -> {
                    paired(outcome.target, invite)
                    _adding.value = null
                    _pairing.value = PairingState.Idle
                }
                is PairOutcome.Failed -> {
                    Log.w(TAG, "pairing failed: ${outcome.reason} (${outcome.detail})")
                    _pairing.value = PairingState.Failed(describe(outcome.reason))
                }
            }
            // Whatever happened, a paired phone must keep syncing.
            ensureRunning()
            startSync()
        }
    }

    /** Null if this phone's key can't be read at the moment. */
    private suspend fun requestPairing(invite: PairingInvite): PairOutcome? {
        try {
            prepareKey()
        } catch (e: Exception) {
            Log.w(TAG, "no key to pair with", e)
            return null
        }
        val code = PairingCode.make(invite.fingerprint, identity.fingerprint)
        return SyncClient.pair(identity, hello, invite, scope) {
            main.post { if (_pairing.value is PairingState.Connecting) _pairing.value = PairingState.AwaitingConfirmation(invite.deviceName, code) }
        }
    }

    /**
     * A key that can't be used any more would make every attempt fail, so pairing is the moment to replace it. But that
     * means pairing every Mac again, and sometimes a key is gone only for a minute: with Macs to lose, wait until it's certain.
     */
    private fun prepareKey() {
        val replaced = (_macs.value.isEmpty() || _phoneKeyBroken.value) && identity.replaceIfBroken()
        // At once, not one by one as they turn this phone away.
        if (replaced) changeMacs { macs -> macs.map { MacState(it.mac.copy(needsPairing = true)) } }
        identity.load()
        _phoneKeyBroken.value = false
    }

    /** The same for the key and the state of the networks. False if they can't be read at the moment. */
    private suspend fun prepareNetwork(): Boolean = try {
        network.open(mayReplace = network.devices.value.isEmpty() || _phoneKeyBroken.value, setAside = store.network::setAside)
        links.values.forEach { it.client.setNetKey(network.netKey) }
        if (!needsOldKey || identity.isLoaded) {
            keystoreFailingSince = 0
            _phoneKeyBroken.value = false
        }
        true
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        Log.w(TAG, "no key to pair with", e)
        false
    }

    /** Pairing by protocol 2. What follows comes as events ([onNetworkEvent]). */
    private fun join(invite: Invite, url: String): Unit = onMain {
        if (pairingJob != null || joining != null) return@onMain
        _pairing.value = PairingState.Connecting
        joining = invite
        joiningUrl = url
        pairingJob = scope.launch(Dispatchers.Main) {
            val isReady = prepareNetwork()
            pairingJob = null
            if (isReady) return@launch network.join(url, separate = null)
            keyFailed()
            endJoining(PairingState.Failed(context.getString(R.string.pair_error_key)))
        }
    }

    private var joiningUrl = ""

    /** The computer has no devices yet: it shares the clipboard with these ([net]), or only with this phone. */
    fun choose(net: String?): Unit = onMain {
        if (joining == null) return@onMain
        _pairing.value = PairingState.Connecting
        network.join(joiningUrl, separate = net == null, net)
    }

    /** The code is the same on both screens. */
    fun confirmCode(): Unit = onMain {
        val state = _pairing.value as? PairingState.Comparing ?: return@onMain
        _pairing.value = PairingState.Confirming(state.name, state.code)
        network.answer(true)
    }

    private fun endJoining(state: PairingState) {
        joining = null
        _pairing.value = state
        // Whatever happened, a paired phone must keep syncing.
        ensureRunning()
        if (active.isEmpty()) network.stop() else startSync()
    }

    private fun onPairing(event: Event) {
        val invite = joining ?: return
        when (event) {
            is Event.Choice -> {
                val circles = circles
                if (circles.isEmpty()) choose(null) else _pairing.value = PairingState.Choosing(event.name, circles, event.limited)
            }
            is Event.Compare -> _pairing.value = PairingState.Comparing(
                event.name, event.digits, event.devices, event.adds, event.limited,
                apart = !event.adds && _devices.value.any { it.net != null && it.net.device.lost == null } && device("${invite.key}") == null,
            )
            is Event.Paired -> joined(event.key)
            is Event.PairingFailed -> {
                Log.w(TAG, "pairing failed: ${event.why}")
                endJoining(PairingState.Failed(describe(event.why)))
            }
            else -> Unit
        }
    }

    /** Both said yes. The other side shows right away who belongs to the network, and then the new device is on the list. */
    private fun joined(key: Id) {
        store.usedInvite = joiningUrl
        scope.launch(Dispatchers.Main) {
            val list = withTimeoutOrNull(JOIN_PATIENCE_MS) { _devices.first { all -> all.any { it.net != null && it.id == "$key" && it.net.device.lost == null } } }
            // It failed after all, or the user has gone on.
            if (joining == null) return@launch
            // The node goes on trying, and the device turns up in the list if that works.
            if (list == null) return@launch endJoining(PairingState.Failed(context.getString(R.string.pair_error_lost)))
            // What was copied before isn't for the new one.
            val copyAt = maxOf(_macs.value.maxOfOrNull { it.mac.handledCopyAt } ?: 0, store.unpairedCopyAt)
            if (copyAt > store.copyAt) withContext(clipThread) { network.outbox.handled(copyAt) }
            // Paired again, maybe under another name: the entry that didn't work any more goes.
            val old = _adding.value?.replacing?.id?.takeIf { it != "$key" }
            val expected = old?.let(::dropMac)?.netKey?.takeIf { it != "$key" }
            network.remove(setOfNotNull(expected, old?.takeIf { device(it)?.status == DeviceStatus.NEEDS_PAIRING }))
            _adding.value = null
            Watchdog.schedule(context)
            endJoining(PairingState.Idle)
        }
    }

    private fun paired(target: MacTarget, invite: PairingInvite) {
        moved -= target.deviceId
        justPaired += target.deviceId
        changeMacs { old ->
            old.map { it.mac }.paired(target, invite.token.toHex(), _adding.value?.replacing?.id, store.unpairedCopyAt)
                .map { mac -> old.firstOrNull { it.mac == mac } ?: MacState(mac) }
        }
        updateLinks()
        _adding.value?.replacing?.let { old -> if (old.net?.device?.lost != null) scope.launch(Dispatchers.Main) { network.remove(setOf(old.id)) } }
        Watchdog.schedule(context)
    }

    fun cancelPairing(): Unit = onMain {
        pairingJob?.cancel()
        pairingJob = null
        pairingWith = null
        if (joining != null) {
            joining = null
            network.cancelJoin()
            if (active.isEmpty()) network.stop()
        }
        _pairing.value = PairingState.Idle
        ensureRunning()
        startSync()
    }

    private fun describe(failure: PairFailure): String = context.getString(
        when (failure) {
            PairFailure.UNREACHABLE -> R.string.pair_error_unreachable
            PairFailure.WRONG_CERTIFICATE -> R.string.pair_error_certificate
            PairFailure.EXPIRED -> R.string.pair_error_expired
            PairFailure.ALREADY_KNOWN -> R.string.pair_error_already_known
            PairFailure.REJECTED -> R.string.pair_error_rejected
            PairFailure.NOT_CONFIRMED -> R.string.pair_error_not_confirmed
            PairFailure.CONNECTION_LOST -> R.string.pair_error_lost
        },
    )

    private fun describe(why: PairError): String = context.getString(
        when (why) {
            PairError.BAD_INVITE -> R.string.pair_error_not_code
            PairError.UNREACHABLE -> R.string.pair_error_unreachable
            PairError.EXPIRED -> R.string.pair_error_expired
            PairError.BUSY -> R.string.pair_error_busy
            PairError.DECLINED -> R.string.pair_error_rejected
            PairError.SUSPICIOUS -> R.string.pair_error_suspicious
            PairError.NOT_ALLOWED -> R.string.refused_not_allowed
            PairError.FULL -> R.string.refused_full
            PairError.KEY_FAILED -> R.string.pair_error_key
            PairError.TWO_NETWORKS, PairError.LOST, PairError.CHOICE -> R.string.pair_error_lost
        },
    )

    /** The Google code scanner couldn't start (no Play services module, camera error, …). */
    fun scannerFailed(reason: String) {
        _pairing.value = PairingState.Failed(context.getString(R.string.pair_error_scanner, reason, context.getString(R.string.onb_paste)))
    }

    fun resetPairing() {
        _pairing.value = PairingState.Idle
    }

    // endregion

    // region Clipboard

    /** Whoever a copy made here goes to. The node is last: it may have to convert an image first. */
    private val outboxes: List<Outbox> get() = activeLinks.map { it.outbox } + listOfNotNull(network.outbox.takeIf { _devices.value.any(::takesCopies) })

    /** In a network, and gets what is copied here without being asked. */
    private fun takesCopies(device: DeviceState) =
        device.net != null && device.enabled && !device.limited && device.net.device.lost == null

    /** Somebody is there to whom the node can give a copy at once. */
    private val isNetThere: Boolean get() = _devices.value.any { takesCopies(it) && it.isConnected }

    /** A copy the user just made that somebody hasn't got yet, as opposed to whatever has been there for hours. */
    private fun isNewCopy(description: ClipDescription): Boolean {
        if (clipboard.isOurs(description)) return false
        val copiedAt = description.timestamp
        return copiedAt == 0L ||
            (System.currentTimeMillis() - copiedAt < SynclikoProtocol.LATEST_MAX_AGE_MS && outboxes.any { !it.hasCopy(copiedAt) })
    }

    /**
     * Sends the current clipboard. Grabs the ClipData on the calling (focused, main) thread and does the
     * conversion — which may read a large image — on a background thread.
     *
     * @param force the user asked for it, so it goes whatever it is; otherwise only a copy somebody hasn't got.
     */
    fun sendCurrentClipboard(force: Boolean = false, onResult: (SendReport) -> Unit = {}) {
        val data = clipboard.snapshot() ?: return onResult(SendReport(SendResult.NOTHING))
        val copiedAt = data.description.timestamp
        // Opening the app sends what was just copied. Something from hours ago isn't "new" any more, and a device may
        // well have a newer copy by now; the button sends anything.
        val isOld = copiedAt != 0L && System.currentTimeMillis() - copiedAt > SEND_ON_OPEN_MAX_AGE_MS
        if (!force && (isOld || outboxes.all { it.hasCopy(copiedAt) })) return onResult(SendReport(SendResult.DUPLICATE))
        scope.launch(Dispatchers.IO) {
            val report = deliver(clipboard.read(data, includeOurs = force), force, copiedAt)
            withContext(Dispatchers.Main) { onResult(report) }
        }
    }

    /** For content shared to Syncliko: [read] runs in the background, then the clip is sent. */
    fun share(read: () -> ClipContent, onResult: (SendReport) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val report = deliver(read(), force = true)
            withContext(Dispatchers.Main) { onResult(report) }
        }
    }

    private suspend fun deliver(content: ClipContent, force: Boolean, copiedAt: Long = 0): SendReport = when (content) {
        is ClipContent.Ready -> {
            // Sent on purpose, it's the newest copy, whenever it was made.
            val clip = if (force) Clip(content.clip.header.copy(createdAt = System.currentTimeMillis()), content.clip.content) else content.clip
            withContext(clipThread) { send(clip, force, copiedAt) }
        }
        ClipContent.Ours -> SendReport(SendResult.DUPLICATE)
        ClipContent.TooLarge -> SendReport(SendResult.TOO_LARGE)
        ClipContent.Unsupported -> SendReport(SendResult.UNSUPPORTED)
        ClipContent.Empty -> SendReport(SendResult.NOTHING)
    }

    /**
     * On [clipThread]. Returns once it's clear what became of the clip at each device.
     *
     * @param copiedAt the clipboard timestamp of this content, if that's where it's from.
     */
    private suspend fun send(clip: Clip, force: Boolean, copiedAt: Long = 0): SendReport {
        val recipients = active
        when {
            _devices.value.isEmpty() -> return SendReport(SendResult.NOT_PAIRED)
            recipients.isEmpty() -> return SendReport(SendResult.ALL_OFF)
            _paused.value -> return SendReport(SendResult.PAUSED)
        }
        // Only servers: sending on purpose can mean nobody else.
        if (recipients.all { it.limited }) return if (force) sendTo(recipients, clip) else SendReport(SendResult.DUPLICATE)
        var all = _macs.value.filter { it.mac.enabled }.mapNotNull { links[it.id]?.outbox } + listOfNotNull(network.outbox.takeIf { recipients.any(::takesCopies) })
        // Not every image can be shown everywhere, or be converted for that.
        if (network.outbox in all && clip.kind == ClipKind.IMAGE && (force || network.outbox.lacks(clip.header.sha256, copiedAt)) && !network.canSend(clip)) {
            all = all - network.outbox
            if (all.isEmpty()) return SendReport(SendResult.UNSUPPORTED)
        }
        val fates = router.send(clip, copiedAt, force, all) {
            // In Recent at once, as not delivered yet: it may never be, and it was copied all the same. An entry with the
            // same content that did arrive stays as it is until this one does.
            val arrivedBefore = _history.value.any { it.header.sha256 == clip.header.sha256 && (it.received || it.delivered) }
            if (!arrivedBefore) record(HistoryItem.of(clip, from = null), clip)
        }
        // The node takes a clip in any case and holds it until somebody comes.
        val isNetAway = fates[network.outbox] == Fate.SENT && !isNetThere
        val waiting = fates.filterValues { it == Fate.WAITING }.keys + if (isNetAway) setOf(network.outbox) else emptySet()
        if (waiting.isNotEmpty()) {
            wake(waiting.mapNotNull { links[it.macId] })
            // Often the connection is just coming up (the app or the screen was off a second ago). Don't call a device offline
            // before it had a chance.
            withTimeoutOrNull(CONNECT_PATIENCE_MS) { waiting.awaitDelivery(clip, someoneHasIt = fates.any { (box, fate) -> fate == Fate.SENT && box !in waiting }) }
        }
        val told = HashMap<DeviceState, Fate>()
        for ((box, before) in fates) {
            val fate = router.review(clip, box, before)
            if (box !== network.outbox) device(box.macId)?.let { told[it] = fate }
            else if (fate == Fate.HAS_IT) _devices.value.filter(::takesCopies).forEach { told[it] = fate }
            else if (fate == Fate.SENT) told += _devices.value.netFates()
            else _devices.value.filter(::takesCopies).forEach { told[it] = Fate.WAITING }
        }
        // It can't connect until it's paired again, so don't promise that it gets the clip. Home shows what to do.
        val honest = told.filterNot { (device, fate) -> fate == Fate.WAITING && device.status == DeviceStatus.NEEDS_PAIRING }
        return SendReport.of(honest.ifEmpty { told }.mapKeys { (device, _) -> device.label })
    }

    /** To servers, which get nothing by themselves. */
    private suspend fun sendTo(servers: List<DeviceState>, clip: Clip): SendReport {
        if (!network.canSend(clip)) return SendReport(SendResult.UNSUPPORTED)
        val ids = servers.mapTo(HashSet()) { it.id }
        fun List<DeviceState>.there() = filter { it.id in ids && it.isConnected }
        if (_devices.value.there().isEmpty()) {
            wake(emptyList())
            withTimeoutOrNull(CONNECT_PATIENCE_MS) { _devices.first { it.there().isNotEmpty() } }
        }
        val there = _devices.value.there()
        // Nothing waits for a server: the user was told that it gets what's sent to it, not what was meant for it once.
        if (there.isEmpty()) return SendReport(SendResult.OFFLINE, servers.associate { it.label to Fate.WAITING })
        record(HistoryItem.of(clip, from = null), clip)
        network.sendTo(there.mapTo(HashSet()) { it.id }, clip)
        return SendReport.of(there.associate { it.label to if (it.status == DeviceStatus.CONNECTED) Fate.SENT else Fate.PAUSED })
    }

    /** Sends what's on the clipboard to one device that gets nothing by itself. */
    fun sendClipboardTo(id: String, onResult: (SendReport) -> Unit) {
        val data = clipboard.snapshot() ?: return onResult(SendReport(SendResult.NOTHING))
        scope.launch(Dispatchers.IO) {
            val content = clipboard.read(data, includeOurs = true)
            val device = device(id)
            val report = when {
                device == null -> SendReport(SendResult.NOT_PAIRED)
                _paused.value -> SendReport(SendResult.PAUSED)
                content is ClipContent.Ready -> withContext(clipThread) { sendTo(listOf(device), content.clip) }
                else -> deliver(content, force = true)
            }
            withContext(Dispatchers.Main) { onResult(report) }
        }
    }

    /** Waits until [clip] has left for these, or for one, if the others have been away for longer. */
    private suspend fun Collection<Outbox>.awaitDelivery(clip: Clip, someoneHasIt: Boolean) {
        fun isDone(box: Outbox) = box.lastSent.value == clip.id && (box !== network.outbox || isNetThere)
        fun isConnecting(box: Outbox) =
            if (box === network.outbox) _devices.value.any { it.net != null && it.status == DeviceStatus.CONNECTING } else device(box.macId)?.status == DeviceStatus.CONNECTING
        combine(map { it.lastSent } + _devices.map { "" }) {
            val missing = filterNot(::isDone)
            missing.isEmpty() || ((someoneHasIt || missing.size < size) && missing.none(::isConnecting))
        }.first { it }
    }

    /** A copy waits for these Macs: see to it that they're looked for. */
    private fun wake(missing: List<MacLink>) = onMain {
        if (_devices.value.none { it.isConnected }) ensureRunning()
        if (_dozing.value) return@onMain onUserPresent()
        missing.forEach { it.client.reconnectNow() }
        if (syncing) network.start()
        searchForAWhile()
    }

    private fun flush(link: MacLink) {
        if (!_paused.value) link.outbox.flush()
    }

    /** [link]'s Mac has the clip [id]; [clip] is it, unless a newer one has been sent since. */
    private fun delivered(id: String, clip: Clip?, link: MacLink) {
        device(link.id)?.let { delivered(id, clip, it.label) }
    }

    private fun delivered(id: String, clip: Clip?, name: String) {
        scope.launch(historyThread) {
            val header = clip?.takeIf(historyStore::put)?.header
            _history.update { it.confirmed(id, header, name, System.currentTimeMillis()) }
            historyStore.save(_history.value, removed)
        }
    }

    private fun received(clip: Clip, link: MacLink) {
        val mac = device(link.id)?.takeIf { it.enabled } ?: return
        take(clip, mac.label, link.outbox) { router.receive(clip, link.outbox) }
    }

    private fun take(clip: Clip, from: String, outbox: Outbox, decide: () -> Incoming) {
        if (_paused.value) return
        val item = HistoryItem.of(clip, from)
        when (decide()) {
            Incoming.IGNORE -> Unit
            Incoming.RECENT_ONLY -> record(item, clip)
            Incoming.TAKE -> {
                capture.noteOwnWrite(clip.header.sha256)
                if (clipboard.write(clip)) router.taken(clip, outbox)
                record(item, clip)
            }
        }
        runCatching { receiveLock.release() }
    }

    // endregion

    // region Networks

    /** One after the other, in the order they happened. */
    private suspend fun onNetworkEvent(event: Event) {
        when (event) {
            is Event.Compare, is Event.Paired, is Event.PairingFailed, is Event.Choice -> withContext(Dispatchers.Main) { onPairing(event) }
            is Event.Received -> withContext(clipThread) {
                val clip = event.clip.toApp() ?: return@withContext
                take(clip, labelOf(event.from), network.outbox) { router.receive(clip, network.outbox, event.clip.header.run { NetCopy(net, event.apply, age) }) }
            }
            is Event.Offered -> {
                val clip = event.clip.toApp() ?: return
                val item = HistoryItem.of(clip, from = labelOf(event.from))
                record(item, clip)
                alerts.offered(item, labelOf(event.from))
            }
            is Event.Delivered -> withContext(clipThread) { delivered(event.id, network.outbox.acknowledged(event.id), labelOf(event.to)) }
            is Event.Asked -> withContext(clipThread) { asked("${event.key}", event.name) }
            is Event.File -> files.update(event.transfer)
            is Event.Joined -> alerts.joined("${event.key}", event.name, event.by)
            is Event.WrongClock -> if (wrongClocks.add(event.name)) _notices.tryEmit(context.getString(R.string.wrong_clock, labelOf(event.name), DateUtils.formatElapsedTime(kotlin.math.abs(event.by) / 1000)))
            // The list tells: what's left of that network has to be paired again.
            is Event.Removed -> Log.i(TAG, "removed from a network by ${event.by}")
            is Event.Declined -> Unit
            is Event.Error -> Log.w(TAG, "network: ${event.message}")
        }
    }

    /** The node knows a device by its name only, and that may be another one's as well. */
    private fun labelOf(name: String) = _devices.value.firstOrNull { it.net?.device?.name == name }?.label ?: name

    private suspend fun asked(id: String, name: String) {
        val clip = network.current()
        // Nothing to give: it's told so, and nobody has to be asked.
        if (clip == null || _paused.value) return network.give(id, false)
        // Who allowed it for a while hardly thought of the password that would be copied next.
        if ((givenUntil[id] ?: 0) > SystemClock.elapsedRealtime() && !clip.header.sensitive) return network.give(id, true)
        ask(Asking(id, labelOf(name), clip.header.sensitive))
    }

    private fun ask(asking: Asking) {
        _asking.update { list -> list.filter { it.id != asking.id } + asking }
        alerts.asked(asking)
    }

    /** The user's answer to a server that asks for the clipboard. */
    fun give(id: String, yes: Boolean, forTenMinutes: Boolean = false) {
        val asking = _asking.value.firstOrNull { it.id == id }
        _asking.update { list -> list.filter { it.id != id } }
        alerts.answered(id)
        // An old notification: whoever asked has hung up since.
        if (asking == null) return
        scope.launch(clipThread) {
            // A password was copied while the question was open. That's not what the user has agreed to.
            if (yes && !asking.isSecret && network.current()?.header?.sensitive == true) return@launch ask(asking.copy(isSecret = true))
            if (yes && forTenMinutes) givenUntil[id] = SystemClock.elapsedRealtime() + TEN_MINUTES_MS
            network.give(id, yes)
        }
    }

    /** From a notification: takes what a server has copied. */
    fun copyOffered(key: String) {
        // In this order: the tap may have started the app, and then the list is still being read.
        scope.launch(historyThread) { _history.value.firstOrNull { it.key == key }?.let { restore(it) { _, _ -> } } }
    }

    fun dismissAlert(tag: String) = alerts.dismiss(tag)

    // endregion

    /** Puts files into a device's queue, and sees to it that it's looked for if it's away. */
    fun sendFiles(id: String, sources: List<FileSource>) {
        val device = device(id) ?: return sources.forEach { it.close() }
        store.lastFileMac = device.id
        val link = links[device.id]
        val queue = link?.client?.files
        if (queue != null) sources.forEach(queue::send) else network.sendFiles(device.id, sources)
        if (!device.isConnected) wake(listOfNotNull(link))
    }

    // region Recent

    private fun record(item: HistoryItem, clip: Clip) {
        scope.launch(historyThread) {
            // The content first: an item in the list can always be opened.
            if (!historyStore.put(clip)) return@launch
            _history.update { it.adding(item) }
            historyStore.save(_history.value, removed)
        }
    }

    private fun saveHistory() {
        scope.launch(historyThread) { historyStore.save(_history.value, removed) }
    }

    fun togglePin(item: HistoryItem) {
        _history.update { list -> list.map { if (it.key == item.key) it.copy(pinned = !it.pinned) else it } }
        saveHistory()
    }

    /** Clears Recent; pinned clips stay. Returns what was removed, for [undoRemoval]. */
    fun clearHistory(): List<HistoryItem> = remove { !it.pinned }

    fun deleteHistoryItem(item: HistoryItem): List<HistoryItem> = remove { it.key == item.key }

    private fun remove(condition: (HistoryItem) -> Boolean): List<HistoryItem> {
        val batch = _history.value.filter(condition)
        removed = batch
        _history.update { list -> list.filterNot(condition) }
        // Deleting a copy that some device hasn't got yet means not sending it there either.
        val contents = batch.mapTo(HashSet()) { it.header.sha256 }
        val ids = batch.mapTo(HashSet()) { it.key }
        scope.launch(clipThread) {
            router.removed(contents, links.values.map { it.outbox } + network.outbox)
            network.forgetCopies(ids)
        }
        saveHistory()
        // Kept a little longer than the message offering to undo. Timed here, not by the message: a rotated screen
        // or a closed app would take that along, and the contents would stay on disk.
        forgetRemoved?.cancel()
        forgetRemoved = scope.launch {
            delay(UNDO_MS)
            if (removed === batch) {
                removed = emptyList()
                saveHistory()
            }
        }
        return batch
    }

    /** Does nothing if something else was removed since: only the latest removal can be undone. */
    fun undoRemoval(batch: List<HistoryItem>) {
        if (removed !== batch) return
        removed = emptyList()
        _history.update { list -> (list + batch.filter { old -> list.none { it.key == old.key } }).sortedByDescending { it.at } }
        saveHistory()
    }

    /** The full text of an entry (the list holds only its beginning). */
    fun readText(item: HistoryItem, onText: (String) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val text = historyStore.clip(item)?.text ?: return@launch
            withContext(Dispatchers.Main) { onText(text) }
        }
    }

    /** For a thumbnail, or to search the whole content. */
    fun contentFile(item: HistoryItem): File? = historyStore.contentFile(item)

    /**
     * Copies a history entry back to the clipboard and to the other devices. [onResult] gets whether it's on the clipboard, and if
     * it isn't, what happened to it on the way to them.
     */
    fun restore(item: HistoryItem, onResult: (copied: Boolean, SendReport?) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val stored = historyStore.clip(item)
            val clip = stored?.let { Clip.make(it.kind, it.header.mime, it.content, store.deviceId, sensitive = it.header.sensitive) }
            var copied = false
            val report = if (clip == null) SendReport(SendResult.NOTHING) else withContext(clipThread) {
                capture.noteOwnWrite(clip.header.sha256)
                copied = clipboard.write(clip)
                // Sending may take a while if a device is away.
                if (copied) scope.launch(Dispatchers.Main) { onResult(true, null) }
                // Servers get only what is meant for them, and this is meant for the clipboard.
                if (active.all { it.limited }) SendReport(SendResult.NOTHING) else send(clip, force = true)
            }
            if (!copied) withContext(Dispatchers.Main) { onResult(false, report) }
        }
    }

    // endregion

    private companion object {
        const val TAG = "Syncliko"
        const val SCREEN_OFF_GRACE_MS = 30_000L
        const val SEARCH_MS = 30_000L
        const val KEYSTORE_RETRY_MS = 5_000L
        const val KEYSTORE_MAX_RETRY_MS = 10 * 60_000L
        const val KEYSTORE_GIVE_UP_MS = 60_000L
        const val CONNECT_PATIENCE_MS = 2_000L
        /** For the first exchange after a pairing. */
        const val JOIN_PATIENCE_MS = 10_000L
        const val TEN_MINUTES_MS = 10 * 60_000L
        const val SEND_ON_OPEN_MAX_AGE_MS = 10 * 60_000L
        /** Longer than the longest snackbar (10 s). */
        const val UNDO_MS = 15_000L
    }
}
