package com.syncliko.android.sync

import android.content.BroadcastReceiver
import android.content.ClipDescription
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.service.quicksettings.TileService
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
import com.syncliko.android.core.PairedMac
import com.syncliko.android.core.Store
import com.syncliko.android.core.adding
import com.syncliko.android.core.confirmed
import com.syncliko.android.core.paired
import com.syncliko.android.files.FileCenter
import com.syncliko.protocol.Clip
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
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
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

sealed interface PairingState {
    data object Idle : PairingState
    data object Connecting : PairingState
    data class AwaitingConfirmation(val macName: String, val code: String) : PairingState
    data class Failed(val reason: String) : PairingState
}

/** The user is about to pair another Mac, or [replacing] once more. */
data class AddingMac(val replacing: MacState?)

/** The Syncliko cobalt, for notifications. */
const val BRAND_COLOR = 0xFF2D4DF2.toInt()

/**
 * App-wide sync logic: everything the paired Macs have in common. What's separate for each is in its [MacLink]. One instance,
 * owned by [com.syncliko.android.SynclikoApp].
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
    private val nsd = NsdDiscovery(context, isWanted = { id -> active.any { it.id == id } }, onFound = ::onFound)

    private val identity = KeystoreIdentity()

    /** Short wake lock while data arrives, so a large clip isn't cut off by the CPU suspending. */
    private val receiveLock = context.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Syncliko:receive").apply { setReferenceCounted(false) }

    private val _macs = MutableStateFlow(labelled(store.macs.map(::MacState)))
    /** All paired Macs, in the order they were paired. */
    val macs: StateFlow<List<MacState>> = _macs.asStateFlow()
    /** The Macs that are switched on: only these keep the app busy. */
    val active: List<MacState> get() = _macs.value.filter { it.mac.enabled }

    /** One per paired Mac, by its id. Changed on the main thread only. */
    @Volatile private var links: Map<String, MacLink> = emptyMap()
    /** Those that may be connected. */
    private val activeLinks: List<MacLink> get() = active.filterNot { it.mac.needsPairing }.mapNotNull { links[it.id] }

    private val _phoneKeyBroken = MutableStateFlow(false)
    /** Android can't read this phone's key any more, so no Mac can be connected. */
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

    private val _adding = MutableStateFlow<AddingMac?>(null)
    /** Set while the screen for pairing one more Mac is open. */
    val adding: StateFlow<AddingMac?> = _adding.asStateFlow()

    /** A pairing link from outside the app (browser, camera) waiting for the user's OK. */
    private val _pendingInvite = MutableStateFlow<PairingInvite?>(null)
    val pendingInvite: StateFlow<PairingInvite?> = _pendingInvite.asStateFlow()

    private val _paused = MutableStateFlow(store.syncPaused)
    val paused: StateFlow<Boolean> = _paused.asStateFlow()

    private val _autoCapture = MutableStateFlow(store.autoCapture)
    val autoCapture: StateFlow<Boolean> = _autoCapture.asStateFlow()

    private val _hideSecrets = MutableStateFlow(store.hideSecrets)
    val hideSecrets: StateFlow<Boolean> = _hideSecrets.asStateFlow()

    private val _dynamicColor = MutableStateFlow(store.dynamicColor)
    val dynamicColor: StateFlow<Boolean> = _dynamicColor.asStateFlow()

    val files = FileCenter(context, scope, _macs, _paused)

    /**
     * One thread for every decision about clips, whichever Mac or app they come from: [router], every [Outbox] and writing
     * a received clip to the clipboard. Two Macs sending at the same moment would otherwise get in each other's way.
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

    init {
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
            combine(_macs, _hostedByAccessibility, _phoneKeyBroken, ::Triple).collect { (macs, hosted, keyBroken) ->
                alerts.update(macs, hasStatusNotification = !hosted, keyBroken)
            }
        }
        // Files need the foreground service even where the accessibility service keeps the app alive. It stops by itself.
        scope.launch { files.busy.map { it.isNotEmpty() }.distinctUntilChanged().collect { if (it) ensureRunning() } }
        scope.launch {
            _macs.map { macs -> macs.map { Triple(it.label, it.mac.enabled, it.isConnected) } }.distinctUntilChanged().drop(1).collect {
                runCatching { TileService.requestListeningState(context, ComponentName(context, ClipboardTileService::class.java)) }
            }
        }
        context.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network): Unit = onMain {
                if (_dozing.value) return@onMain
                // A new default network: the old sockets may be bound to a network that's gone.
                ensureAlive(staleMs = 0)
                searchForAWhile()
            }

            override fun onLost(network: Network) {
                if (!_dozing.value) activeLinks.forEach { it.client.dropConnection("network lost") }
            }
        })
        scope.launch(historyThread) {
            val saved = historyStore.load()
            _history.update { new -> new + saved.filter { old -> new.none { it.header.sha256 == old.header.sha256 } } }
        }
    }

    /** Short, human-comparable form of this phone's certificate fingerprint. */
    val phoneFingerprint: String
        get() = runCatching { identity.fingerprint.toHex().take(16).chunked(4).joinToString(" ") }.getOrDefault("—")

    // region Macs

    private fun labelled(macs: List<MacState>): List<MacState> =
        macs.zip(uniqueNames(macs.map { it.mac.name })) { mac, label -> if (mac.label == label) mac else mac.copy(label = label) }

    /** Every change to the Macs goes through here, from any thread, so what's saved is always what's shown. */
    @Synchronized
    private fun changeMacs(change: (List<MacState>) -> List<MacState>) {
        val before = _macs.value
        val after = labelled(change(before))
        _macs.value = after
        val macs = after.map { it.mac }
        if (macs != before.map { it.mac }) store.macs = macs
    }

    private fun changeMac(id: String, change: (MacState) -> MacState) = changeMacs { macs -> macs.map { if (it.id == id) change(it) else it } }

    private fun macState(id: String): MacState? = _macs.value.firstOrNull { it.id == id }

    /** Opens a link for every new Mac and closes those of Macs that are gone. */
    private fun updateLinks() {
        val old = links
        links = _macs.value.associate { it.id to (old[it.id] ?: link(it.mac)) }
        for (link in old.values.filter { it.id !in links }) {
            files.remove(link.id)
            link.close()
            nsd.forget(link.id)
        }
    }

    private fun link(mac: PairedMac): MacLink {
        val client = SyncClient(
            identity,
            hello,
            scope,
            discover = { listOfNotNull(nsd.address(mac.id)) },
            clock = SystemClock::elapsedRealtime,
            onFrame = { runCatching { receiveLock.acquire(10_000) } },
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
        val wasConnected = macState(link.id)?.isConnected == true
        if (state is SyncClient.State.Connected && !wasConnected) link.outbox.connected()
        changeMac(link.id) { old ->
            when (state) {
                is SyncClient.State.Connected -> {
                    val name = state.peer.deviceName.ifBlank { old.mac.name }
                    old.copy(mac = old.mac.copy(target = old.mac.target.copy(name = name)), connection = state, problem = ConnectionProblem.NONE)
                }
                is SyncClient.State.Waiting -> old.copy(
                    connection = state,
                    problem = when (state.problem) {
                        com.syncliko.transport.ConnectionProblem.MAC_FORGOT_PHONE -> ConnectionProblem.MAC_FORGOT_PHONE
                        com.syncliko.transport.ConnectionProblem.MAC_IDENTITY_CHANGED -> ConnectionProblem.MAC_IDENTITY_CHANGED
                        null -> ConnectionProblem.NONE
                    },
                )
                else -> old.copy(connection = state)
            }
        }
        if (state is SyncClient.State.Connected) flush(link)
        onMain(::updateDiscovery)
    }

    /** Switches syncing with one Mac on or off; the others go on. */
    fun setEnabled(id: String, enabled: Boolean): Unit = onMain {
        val link = links[id]?.takeIf { macState(id)?.mac?.enabled != enabled } ?: return@onMain
        changeMac(id) { MacState(it.mac.copy(enabled = enabled)) }
        if (enabled) {
            Watchdog.schedule(context)
            ensureRunning()
            startSync()
            searchForAWhile()
        } else {
            link.client.stop()
            scope.launch(clipThread) { link.outbox.drop { true } }
            stopIfAllOff()
        }
    }

    fun unpair(id: String): Unit = onMain {
        // What was meant for one Mac must not reach the next one.
        macState(id)?.let { store.unpairedCopyAt = maxOf(store.unpairedCopyAt, it.mac.handledCopyAt) }
        changeMacs { macs -> macs.filterNot { it.id == id } }
        updateLinks()
        if (_macs.value.isEmpty()) scope.launch(clipThread) { router.reset(emptyList()) }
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

    /** Keeps sync running if there's a Mac to sync with: directly under the accessibility service, else via [SyncService]. */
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
        if (!identity.isLoaded) return@onMain loadIdentity()
        for (state in active) {
            if (state.id != pairingWith && !state.mac.needsPairing) links[state.id]?.client?.start(state.mac.target)
        }
    }

    /** Reads the phone's key, which may take a moment or fail, and carries on with [startSync]. */
    private fun loadIdentity() {
        if (identityJob?.isActive == true) return
        main.removeCallbacks(retryStart)
        identityJob = scope.launch(Dispatchers.Main) {
            val failure = withContext(Dispatchers.IO) { runCatching { identity.load() }.exceptionOrNull() }
            identityJob = null
            if (failure == null) {
                keystoreRetryMs = KEYSTORE_RETRY_MS
                keystoreFailingSince = 0
                _phoneKeyBroken.value = false
                startSync()
                return@launch
            }
            Log.w(TAG, "Keystore unavailable, trying again in $keystoreRetryMs ms", failure)
            keyFailed()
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
    private fun ensureAlive(staleMs: Long = 60_000) =
        activeLinks.forEach { link -> scope.launch { link.client.ensureAlive(staleMs) } }

    /**
     * Screen off: nobody copies anything and Mac → phone copies are fetched on reconnect (the Mac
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
            updateDiscovery()
        }
    }

    private var searchUntil = 0L
    private val endSearch = Runnable { updateDiscovery() }

    /** Something happened that may have brought a missing Mac closer, or the user wants it now. */
    private fun searchForAWhile() {
        searchUntil = SystemClock.elapsedRealtime() + SEARCH_MS
        updateDiscovery()
    }

    /**
     * Looks for the missing Macs on the local network: all the time while none is connected, else only for a while. One that
     * stays at the office mustn't cost a day of multicast at home.
     */
    private fun updateDiscovery() {
        main.removeCallbacks(endSearch)
        val (connected, missing) = activeLinks.partition { it.isConnected }
        val left = searchUntil - SystemClock.elapsedRealtime()
        when {
            !syncing || _dozing.value || missing.isEmpty() || (connected.isNotEmpty() && left <= 0) -> nsd.stop()
            // Bonjour only with the local-network permission; otherwise Android 17 shows a picker each time.
            LocalNetwork.isGranted(context) -> {
                nsd.start()
                if (connected.isNotEmpty()) main.postDelayed(endSearch, left)
            }
        }
    }

    private fun onFound(id: String) {
        val link = links[id] ?: return
        if (!_dozing.value && !link.isConnected) link.client.reconnectNow()
    }

    fun setPaused(paused: Boolean) {
        store.syncPaused = paused
        _paused.value = paused
        // Paused means paused: a copy still waiting for a Mac doesn't slip out when it shows up.
        if (paused) scope.launch(clipThread) { router.reset(links.values.map { it.outbox }) }
        links.values.forEach { it.client.setPaused(paused) }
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

    /** Opens the pairing screen, for one more Mac or to pair again with [replacing]. Nothing changes until that succeeds. */
    fun startAdding(replacing: MacState? = null) {
        _adding.value = AddingMac(replacing)
    }

    fun stopAdding() {
        _adding.value = null
    }

    /** A link from outside the app: never pair silently, ask the user first. */
    fun offerInvite(url: String) {
        val invite = PairingInvite.parse(url) ?: return
        // Android repeats the link that once started the app, for example after an update. It has done its job.
        if (macState(invite.deviceId)?.mac?.usedInvite == invite.token.toHex()) return
        _pendingInvite.value = invite
    }

    /** The Mac that pairing with [invite] would remove from the list or give a new identity, if any. */
    fun replacedBy(invite: PairingInvite): MacState? = when (val known = macState(invite.deviceId)) {
        null -> _adding.value?.replacing?.let { macState(it.id) }
        else -> known.takeUnless { it.mac.target.fingerprint.contentEquals(invite.fingerprint) }
    }

    fun confirmInvite() {
        val invite = _pendingInvite.value ?: return
        _pendingInvite.value = null
        pair(invite)
    }

    fun dismissInvite() {
        _pendingInvite.value = null
    }

    /** Pairing the user started in the app (scanner, pasted link). */
    fun pair(url: String) {
        val invite = PairingInvite.parse(url)
        if (invite == null) {
            _pairing.value = PairingState.Failed(context.getString(R.string.pair_error_not_code))
            return
        }
        pair(invite)
    }

    private fun pair(invite: PairingInvite): Unit = onMain {
        if (pairingJob != null) return@onMain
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
            // With every Mac switched off nobody else tries to read the key and finds out that it's gone for good.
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

    private fun paired(target: MacTarget, invite: PairingInvite) {
        changeMacs { old ->
            old.map { it.mac }.paired(target, invite.token.toHex(), _adding.value?.replacing?.id, store.unpairedCopyAt)
                .map { mac -> old.firstOrNull { it.mac == mac } ?: MacState(mac) }
        }
        updateLinks()
        Watchdog.schedule(context)
    }

    fun cancelPairing(): Unit = onMain {
        pairingJob?.cancel()
        pairingJob = null
        pairingWith = null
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

    /** The Google code scanner couldn't start (no Play services module, camera error, …). */
    fun scannerFailed(reason: String) {
        _pairing.value = PairingState.Failed(context.getString(R.string.pair_error_scanner, reason, context.getString(R.string.onb_paste)))
    }

    fun resetPairing() {
        _pairing.value = PairingState.Idle
    }

    // endregion

    // region Clipboard

    /** A copy the user just made that some Mac hasn't got yet, as opposed to whatever has been there for hours. */
    private fun isNewCopy(description: ClipDescription): Boolean {
        if (clipboard.isOurs(description)) return false
        val copiedAt = description.timestamp
        return copiedAt == 0L ||
            (System.currentTimeMillis() - copiedAt < SynclikoProtocol.LATEST_MAX_AGE_MS && activeLinks.any { !it.outbox.hasCopy(copiedAt) })
    }

    /**
     * Sends the current clipboard. Grabs the ClipData on the calling (focused, main) thread and does the
     * conversion — which may read a large image — on a background thread.
     *
     * @param force the user asked for it, so it goes whatever it is; otherwise only a copy some Mac hasn't got.
     */
    fun sendCurrentClipboard(force: Boolean = false, onResult: (SendReport) -> Unit = {}) {
        val data = clipboard.snapshot() ?: return onResult(SendReport(SendResult.NOTHING))
        val copiedAt = data.description.timestamp
        // Opening the app sends what was just copied. Something from hours ago isn't "new" any more, and a Mac may
        // well have a newer copy by now; the button sends anything.
        val isOld = copiedAt != 0L && System.currentTimeMillis() - copiedAt > SEND_ON_OPEN_MAX_AGE_MS
        if (!force && (isOld || activeLinks.all { it.outbox.hasCopy(copiedAt) })) return onResult(SendReport(SendResult.DUPLICATE))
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
     * On [clipThread]. Returns once it's clear what became of the clip at each Mac.
     *
     * @param copiedAt the clipboard timestamp of this content, if that's where it's from.
     */
    private suspend fun send(clip: Clip, force: Boolean, copiedAt: Long = 0): SendReport {
        val recipients = active
        when {
            _macs.value.isEmpty() -> return SendReport(SendResult.NOT_PAIRED)
            recipients.isEmpty() -> return SendReport(SendResult.ALL_OFF)
            _paused.value -> return SendReport(SendResult.PAUSED)
        }
        val byOutbox = recipients.mapNotNull { state -> links[state.id]?.let { it.outbox to state } }.toMap()
        val fates = router.send(clip, copiedAt, force, byOutbox.keys.toList()) {
            // In Recent at once, as not delivered yet: it may never be, and it was copied all the same. An entry with the
            // same content that did arrive stays as it is until this one does.
            val arrivedBefore = _history.value.any { it.header.sha256 == clip.header.sha256 && (it.received || it.delivered) }
            if (!arrivedBefore) record(HistoryItem.of(clip, from = null), clip)
        }
        val waiting = fates.filterValues { it == Fate.WAITING }.keys
        if (waiting.isNotEmpty()) {
            wake(waiting.mapNotNull { links[it.macId] })
            // Often the connection is just coming up (the app or the screen was off a second ago). Don't call a Mac offline
            // before it had a chance.
            withTimeoutOrNull(CONNECT_PATIENCE_MS) { waiting.awaitDelivery(clip, someoneHasIt = Fate.SENT in fates.values) }
        }
        val reviewed = fates.mapValues { (mac, fate) -> router.review(clip, mac, fate) }
        // It can't connect until it's paired again, so don't promise that it gets the clip. Home shows what to do.
        val told = reviewed.filterNot { (mac, fate) -> fate == Fate.WAITING && macState(mac.macId)?.status == MacStatus.NEEDS_PAIRING }
        return SendReport.of(told.ifEmpty { reviewed }.mapKeys { (mac, _) -> byOutbox.getValue(mac).label })
    }

    /** Waits until [clip] has left for these Macs, or for one, if the others have been away for longer. */
    private suspend fun Collection<Outbox>.awaitDelivery(clip: Clip, someoneHasIt: Boolean) {
        combine(map { it.lastSent } + _macs.map { "" }) {
            val missing = filter { it.lastSent.value != clip.id }
            missing.isEmpty() || ((someoneHasIt || missing.size < size) && missing.none { macState(it.macId)?.status == MacStatus.CONNECTING })
        }.first { it }
    }

    /** A copy waits for these Macs: see to it that they're looked for. */
    private fun wake(missing: List<MacLink>) = onMain {
        if (activeLinks.none { it.isConnected }) ensureRunning()
        if (_dozing.value) return@onMain onUserPresent()
        missing.forEach { it.client.reconnectNow() }
        searchForAWhile()
    }

    private fun flush(link: MacLink) {
        if (!_paused.value) link.outbox.flush()
    }

    /** [link]'s Mac has the clip [id]; [clip] is it, unless a newer one has been sent since. */
    private fun delivered(id: String, clip: Clip?, link: MacLink) {
        val name = macState(link.id)?.label ?: return
        scope.launch(historyThread) {
            val header = clip?.takeIf(historyStore::put)?.header
            _history.update { it.confirmed(id, header, name, System.currentTimeMillis()) }
            historyStore.save(_history.value, removed)
        }
    }

    private fun received(clip: Clip, link: MacLink) {
        val mac = macState(link.id)?.takeIf { it.mac.enabled } ?: return
        if (_paused.value) return
        val item = HistoryItem.of(clip, from = mac.label)
        when (router.receive(clip, link.outbox)) {
            Incoming.IGNORE -> Unit
            Incoming.RECENT_ONLY -> record(item, clip)
            Incoming.TAKE -> {
                capture.noteOwnWrite(clip.header.sha256)
                if (clipboard.write(clip)) router.taken(clip, link.outbox)
                record(item, clip)
            }
        }
        runCatching { receiveLock.release() }
    }

    // endregion

    /** Puts files into a Mac's queue, and sees to it that the Mac is looked for if it's away. */
    fun sendFiles(id: String, sources: List<FileSource>) {
        val link = links[id]
        val queue = link?.client?.files ?: return sources.forEach { it.close() }
        store.lastFileMac = id
        sources.forEach(queue::send)
        if (!link.isConnected) wake(listOf(link))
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
        // Deleting a copy that some Mac hasn't got yet means not sending it there either.
        val contents = batch.mapTo(HashSet()) { it.header.sha256 }
        scope.launch(clipThread) { router.removed(contents, links.values.map { it.outbox }) }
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

    /** For a thumbnail. */
    fun imageFile(item: HistoryItem): File? = historyStore.contentFile(item)

    /**
     * Copies a history entry back to the clipboard and to the Macs. [onResult] gets whether it's on the clipboard, and if
     * it isn't, what happened to it on the way to the Macs.
     */
    fun restore(item: HistoryItem, onResult: (copied: Boolean, SendReport?) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val stored = historyStore.clip(item)
            val clip = stored?.let { Clip.make(it.kind, it.header.mime, it.content, store.deviceId, sensitive = it.header.sensitive) }
            var copied = false
            val report = if (clip == null) SendReport(SendResult.NOTHING) else withContext(clipThread) {
                capture.noteOwnWrite(clip.header.sha256)
                copied = clipboard.write(clip)
                // Sending may take a while if a Mac is away.
                if (copied) scope.launch(Dispatchers.Main) { onResult(true, null) }
                send(clip, force = true)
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
        const val SEND_ON_OPEN_MAX_AGE_MS = 10 * 60_000L
        /** Longer than the longest snackbar (10 s). */
        const val UNDO_MS = 15_000L
    }
}
