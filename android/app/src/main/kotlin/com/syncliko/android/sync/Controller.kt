package com.syncliko.android.sync

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ClipDescription
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.service.quicksettings.TileService
import androidx.core.app.NotificationCompat
import com.syncliko.android.capture.ClipboardTileService
import com.syncliko.android.capture.CopyAccessibilityService
import com.syncliko.android.ui.MainActivity
import android.net.ConnectivityManager
import android.net.Network
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat
import com.syncliko.android.BuildConfig
import com.syncliko.android.R
import com.syncliko.android.capture.CaptureEngine
import com.syncliko.android.core.ClipboardBridge
import com.syncliko.android.core.ClipContent
import com.syncliko.android.core.HistoryItem
import com.syncliko.android.core.HistoryStore
import com.syncliko.android.core.KeystoreIdentity
import com.syncliko.android.core.LocalNetwork
import com.syncliko.android.core.Store
import com.syncliko.protocol.Clip
import com.syncliko.protocol.Hello
import com.syncliko.protocol.PairingCode
import com.syncliko.protocol.PairingInvite
import com.syncliko.protocol.Platform
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.protocol.toHex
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
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File
import java.util.concurrent.atomic.AtomicReference

sealed interface PairingState {
    data object Idle : PairingState
    data object Connecting : PairingState
    data class AwaitingConfirmation(val macName: String, val code: String) : PairingState
    data class Failed(val reason: String) : PairingState
}

enum class SendResult { SENT, QUEUED, NOTHING, UNSUPPORTED, DUPLICATE, PAUSED, PAUSED_ON_MAC, TOO_LARGE, NOT_PAIRED }

/** Why the connection keeps failing, when it's something the user can fix. */
enum class ConnectionProblem { NONE, MAC_FORGOT_PHONE, MAC_IDENTITY_CHANGED, PHONE_KEY_BROKEN }

/** The Syncliko cobalt, for notifications. */
const val BRAND_COLOR = 0xFF2D4DF2.toInt()

/** App-wide sync logic. One instance, owned by [com.syncliko.android.SynclikoApp]. */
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
    private val nsd = NsdDiscovery(context) { store.pairedMac?.deviceId }

    private val identity = KeystoreIdentity()

    /** Short wake lock while data arrives, so a large clip isn't cut off by the CPU suspending. */
    private val receiveLock = context.getSystemService(PowerManager::class.java)
        .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Syncliko:receive").apply { setReferenceCounted(false) }

    private val lazyClient = lazy {
        SyncClient(
            identity,
            hello,
            scope,
            discover = { listOfNotNull(nsd.latest) },
            clock = SystemClock::elapsedRealtime,
            onFrame = { runCatching { receiveLock.acquire(10_000) } },
        ).also { observe(it) }
    }
    private val client: SyncClient by lazyClient
    /** The client once sync has started, null before. */
    private val running: SyncClient? get() = if (lazyClient.isInitialized()) lazyClient.value else null

    private val _mac = MutableStateFlow(store.pairedMac)
    val mac: StateFlow<MacTarget?> = _mac.asStateFlow()

    private val _connection = MutableStateFlow<SyncClient.State>(SyncClient.State.Idle)
    val connection: StateFlow<SyncClient.State> = _connection.asStateFlow()

    private val power = context.getSystemService(PowerManager::class.java)

    /** Disconnected on purpose because the screen is off (see [onScreenOff]). */
    private val _dozing = MutableStateFlow(false)
    val dozing: StateFlow<Boolean> = _dozing.asStateFlow()
    private var doze: kotlinx.coroutines.Job? = null

    private val _hostedByAccessibility = MutableStateFlow(false)
    /** True while the accessibility service, not the foreground service, keeps sync running. */
    val hostedByAccessibility: StateFlow<Boolean> = _hostedByAccessibility.asStateFlow()

    private val _problem = MutableStateFlow(ConnectionProblem.NONE)
    val problem: StateFlow<ConnectionProblem> = _problem.asStateFlow()

    private val _history = MutableStateFlow<List<HistoryItem>>(emptyList())
    val history: StateFlow<List<HistoryItem>> = _history.asStateFlow()

    private val _pairing = MutableStateFlow<PairingState>(PairingState.Idle)
    val pairing: StateFlow<PairingState> = _pairing.asStateFlow()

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

    val capture = CaptureEngine(
        context,
        isEnabled = { _autoCapture.value && !_paused.value && _mac.value != null },
        snapshot = { clipboard.snapshot() },
        isNewCopy = ::isNewCopy,
        convert = { (clipboard.read(it) as? ClipContent.Ready)?.clip },
        onCaptured = { clip, copiedAt -> send(clip, force = false, copiedAt = copiedAt) },
    )

    private val echo = EchoGuard()
    /** The clip on the clipboard as far as we know, for a Mac that asks after reconnecting. */
    @Volatile private var lastLocal: Clip? = null
    /** Id of the clip the Mac confirmed last, and when. */
    @Volatile private var confirmed: Pair<String, Long>? = null

    /** A clip copied while offline (or not acknowledged); sent as soon as we reconnect (if still fresh). */
    private class Pending(val clip: Clip, val copiedAt: Long) {
        private val since = SystemClock.elapsedRealtime()
        val queuedFor: Long get() = SystemClock.elapsedRealtime() - since
    }
    private val pending = AtomicReference<Pending?>(null)
    /** The clip that left the phone last; the Mac's acknowledgement turns "on its way" into "delivered". */
    @Volatile private var onItsWay: Pending? = null
    /** Its id, for a sender waiting for a connection to come up. */
    private val lastSent = MutableStateFlow<String?>(null)

    /** Ids of clips already received. The Mac may offer one again after a reconnect. */
    private val receivedIds = ArrayDeque<String>()
    @Volatile private var connectedAt = 0L

    /** One thread for everything that touches the history files, so writes land in order. */
    @OptIn(ExperimentalCoroutinesApi::class)
    private val historyThread = Dispatchers.IO.limitedParallelism(1)
    /** Clips just deleted or cleared; their contents are kept until the chance to undo is over. */
    @Volatile private var removed: List<HistoryItem> = emptyList()
    private var forgetRemoved: Job? = null

    private var pairingJob: Job? = null

    init {
        nsd.onFound = { if (!_dozing.value) running?.reconnectNow() }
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
            combine(_problem, _hostedByAccessibility) { problem, hosted -> problem.takeIf { hosted } ?: ConnectionProblem.NONE }
                .distinctUntilChanged()
                .collect(::showProblemAlert)
        }
        context.getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (_mac.value == null || _dozing.value) return
                // A new default network: the old socket may be bound to a network that's gone.
                scope.launch { running?.ensureAlive(staleMs = 0) }
            }

            override fun onLost(network: Network) {
                if (_mac.value != null && !_dozing.value) running?.dropConnection("network lost")
            }
        })
        scope.launch(historyThread) {
            val saved = historyStore.load()
            _history.update { new -> new + saved.filter { old -> new.none { it.header.sha256 == old.header.sha256 } } }
        }
    }

    val isConnected: Boolean get() = _connection.value is SyncClient.State.Connected

    /** Short, human-comparable form of this phone's certificate fingerprint. */
    val phoneFingerprint: String
        get() = runCatching { identity.fingerprint.toHex().take(16).chunked(4).joinToString(" ") }.getOrDefault("—")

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

    /** Keeps sync running if paired: directly under the accessibility service, else via [SyncService]. */
    fun ensureRunning(): Unit = onMain {
        if (_mac.value == null) return@onMain
        if (accessibilityHosted) {
            _hostedByAccessibility.value = true
            if (SyncService.running) context.stopService(SyncService.intent(context))
            startSync()
            return@onMain
        }
        _hostedByAccessibility.value = false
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

    /** Idempotent: safe to call from every service start. */
    fun startSync(): Unit = onMain {
        val target = _mac.value ?: return@onMain
        // Connecting to the current Mac while pairing with another one would only get in the way.
        if (pairingJob != null) return@onMain
        capture.start()
        // Started with the screen off (boot, watchdog, service restart): connect when the screen comes on.
        if (!power.isInteractive) {
            _dozing.value = true
            return@onMain
        }
        doze?.cancel()
        _dozing.value = false
        startDiscovery()
        if (identity.isLoaded) client.start(target) else loadIdentity()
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
                if (_problem.value == ConnectionProblem.PHONE_KEY_BROKEN) _problem.value = ConnectionProblem.NONE
                startSync()
                return@launch
            }
            Log.w(TAG, "Keystore unavailable, trying again in $keystoreRetryMs ms", failure)
            val now = SystemClock.elapsedRealtime()
            if (keystoreFailingSince == 0L) keystoreFailingSince = now
            // It isn't going to pass: say so instead of "Connecting…" forever. Pairing makes a new key.
            if (now - keystoreFailingSince >= KEYSTORE_GIVE_UP_MS) _problem.value = ConnectionProblem.PHONE_KEY_BROKEN
            main.postDelayed(retryStart, keystoreRetryMs)
            keystoreRetryMs = (keystoreRetryMs * 2).coerceAtMost(KEYSTORE_MAX_RETRY_MS)
        }
    }

    private var identityJob: Job? = null
    private val retryStart = Runnable { startSync() }
    private var keystoreRetryMs = KEYSTORE_RETRY_MS
    /** When reading the key failed first, 0 if it didn't. */
    private var keystoreFailingSince = 0L

    fun stopSync(): Unit = onMain {
        doze?.cancel()
        main.removeCallbacks(retryStart)
        identityJob?.cancel()
        identityJob = null
        running?.stop()
        nsd.stop()
        capture.stop()
    }

    fun reconnectNow(): Unit = onMain { if (!_dozing.value && _mac.value != null) startSync() }

    /** Screen turned on / phone unlocked: connect (or verify the connection) before the user needs it. */
    fun onUserPresent(): Unit = onMain {
        if (_mac.value == null) return@onMain
        doze?.cancel()
        doze = null
        if (_dozing.value) {
            Log.i(TAG, "screen on: reconnecting")
            startSync()
        } else {
            scope.launch { running?.ensureAlive() }
        }
    }

    /**
     * Screen off: nobody copies anything and Mac → phone copies are fetched on reconnect (the Mac
     * keeps its latest copy for [SynclikoProtocol.LATEST_MAX_AGE_MS]). So after a short grace period
     * we close the connection and stop discovery: no keepalives, no reconnect attempts, no multicast
     * while the phone sleeps. The grace period avoids reconnecting after a brief screen timeout.
     */
    fun onScreenOff(): Unit = onMain {
        if (_mac.value == null || _dozing.value) return@onMain
        doze?.cancel()
        doze = scope.launch(Dispatchers.Main) {
            delay(SCREEN_OFF_GRACE_MS)
            if (power.isInteractive) return@launch
            Log.i(TAG, "screen off: closing the connection until the screen is back on")
            _dozing.value = true
            running?.stop()
            nsd.stop()
        }
    }

    /** Bonjour only with the local-network permission; otherwise Android 17 shows a picker each time. */
    private fun startDiscovery() {
        if (LocalNetwork.isGranted(context)) nsd.start()
    }

    fun setPaused(paused: Boolean) {
        store.syncPaused = paused
        _paused.value = paused
        // Paused means paused: a copy still waiting for the Mac doesn't slip out when it shows up.
        if (paused) dropQueued { true }
        running?.setPaused(paused)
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

    /** A link from outside the app: never pair silently, ask the user first. */
    fun offerInvite(url: String) {
        val invite = PairingInvite.parse(url) ?: return
        // Android repeats the link that once started the app, for example after an update. It has done its job.
        if (invite.token.toHex() == store.usedInvite && invite.deviceId == _mac.value?.deviceId) return
        _pendingInvite.value = invite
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
        stopSync()
        pairingJob = scope.launch(Dispatchers.Main) {
            val outcome = try {
                withContext(Dispatchers.IO) {
                    // A key that can't be used any more would make every attempt fail. Pairing starts from scratch
                    // anyway, so this is the moment to replace it.
                    identity.replaceIfBroken()
                    val code = PairingCode.make(invite.fingerprint, identity.fingerprint)
                    SyncClient.pair(identity, hello, invite, scope) {
                        main.post { if (_pairing.value is PairingState.Connecting) _pairing.value = PairingState.AwaitingConfirmation(invite.deviceName, code) }
                    }
                }
            } catch (e: CancellationException) {
                throw e // cancelPairing has cleaned up
            } catch (e: Exception) {
                Log.w(TAG, "pairing failed", e)
                PairOutcome.Failed(PairFailure.CONNECTION_LOST, e.message)
            }
            ensureActive()
            pairingJob = null
            when (outcome) {
                is PairOutcome.Paired -> {
                    if (_mac.value?.deviceId != outcome.target.deviceId) forgetClips()
                    store.pairedMac = outcome.target
                    store.usedInvite = invite.token.toHex()
                    _mac.value = outcome.target
                    _problem.value = ConnectionProblem.NONE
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

    fun cancelPairing(): Unit = onMain {
        pairingJob?.cancel()
        pairingJob = null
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

    fun unpair(): Unit = onMain {
        pairingJob?.cancel()
        pairingJob = null
        stopSync()
        context.stopService(SyncService.intent(context))
        store.pairedMac = null
        _mac.value = null
        _problem.value = ConnectionProblem.NONE
        _pairing.value = PairingState.Idle
        forgetClips()
    }

    /** What was meant for one Mac must not reach the next one. */
    private fun forgetClips() {
        dropQueued { true }
        echo.reset()
        nsd.forget()
    }

    // endregion

    // region Clipboard

    /** Forgets clips that wait to be sent, or to be sent again. */
    private fun dropQueued(condition: (Clip) -> Boolean) {
        pending.get()?.let { if (condition(it.clip)) pending.compareAndSet(it, null) }
        if (onItsWay?.clip?.let(condition) == true) onItsWay = null
        if (lastLocal?.let(condition) == true) {
            lastLocal = null
            echo.reset() // copied again, it's to be sent after all
        }
    }

    /** Asked of the client itself: [connection] follows it with a delay. */
    private val macIsPaused: Boolean get() = (running?.state?.value as? SyncClient.State.Connected)?.peer?.paused == true

    /** A copy the user just made that hasn't reached the Mac yet, as opposed to whatever has been there for hours. */
    private fun isNewCopy(description: ClipDescription): Boolean {
        if (clipboard.isOurs(description)) return false
        val copiedAt = description.timestamp
        return copiedAt == 0L || (copiedAt != store.handledCopyAt && System.currentTimeMillis() - copiedAt < SynclikoProtocol.LATEST_MAX_AGE_MS)
    }

    /**
     * Sends the current clipboard. Grabs the ClipData on the calling (focused, main) thread and does the
     * conversion — which may read a large image — on a background thread.
     *
     * @param force the user asked for it, so it goes whatever it is; otherwise only a copy the Mac hasn't got.
     */
    fun sendCurrentClipboard(force: Boolean = false, onResult: (SendResult) -> Unit = {}) {
        val data = clipboard.snapshot() ?: return onResult(SendResult.NOTHING)
        val copiedAt = data.description.timestamp
        // Opening the app sends what was just copied. Something from hours ago isn't "new" any more, and the Mac may
        // well have a newer copy by now; the button sends anything.
        val isOld = copiedAt != 0L && System.currentTimeMillis() - copiedAt > SEND_ON_OPEN_MAX_AGE_MS
        val isKnown = copiedAt != 0L && copiedAt in listOf(store.handledCopyAt, onItsWay?.copiedAt, pending.get()?.copiedAt)
        if (!force && (isOld || isKnown)) return onResult(SendResult.DUPLICATE)
        scope.launch(Dispatchers.IO) {
            val result = deliver(clipboard.read(data, includeOurs = force), force, copiedAt)
            withContext(Dispatchers.Main) { onResult(result) }
        }
    }

    /** For content shared to Syncliko: [read] runs in the background, then the clip is sent. */
    fun share(read: () -> ClipContent, onResult: (SendResult) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val result = deliver(read(), force = true)
            withContext(Dispatchers.Main) { onResult(result) }
        }
    }

    private suspend fun deliver(content: ClipContent, force: Boolean, copiedAt: Long = 0): SendResult = when (content) {
        is ClipContent.Ready -> {
            // Sent on purpose, it's the newest copy, whenever it was made.
            val clip = if (force) Clip(content.clip.header.copy(createdAt = System.currentTimeMillis()), content.clip.content) else content.clip
            val result = send(clip, force, copiedAt)
            // Often the connection is just coming up (the app or the screen was off a second ago). Don't call the
            // Mac offline before it had a chance.
            val sentAfterAll = result == SendResult.QUEUED && withTimeoutOrNull(CONNECT_PATIENCE_MS) { lastSent.first { it == content.clip.id } } != null
            when {
                sentAfterAll -> SendResult.SENT
                result == SendResult.QUEUED && macIsPaused -> SendResult.PAUSED_ON_MAC
                else -> result
            }
        }
        ClipContent.Ours -> SendResult.DUPLICATE
        ClipContent.TooLarge -> SendResult.TOO_LARGE
        ClipContent.Unsupported -> SendResult.UNSUPPORTED
        ClipContent.Empty -> SendResult.NOTHING
    }

    /** @param copiedAt the clipboard timestamp of this content, if that's where it's from. */
    private fun send(clip: Clip, force: Boolean, copiedAt: Long = 0): SendResult {
        if (_mac.value == null) return SendResult.NOT_PAIRED
        if (_paused.value) return SendResult.PAUSED
        val hash = clip.header.sha256
        val known = _history.value.firstOrNull { it.header.sha256 == hash }
        if (!force && echo.shouldSuppress(hash)) {
            if (copiedAt != 0L && known != null && (known.received || known.delivered)) store.handledCopyAt = copiedAt
            return SendResult.DUPLICATE
        }
        if (macIsPaused) {
            if (known == null) record(clip, received = false, delivered = false)
            return SendResult.PAUSED_ON_MAC
        }
        echo.note(hash)
        lastLocal = clip
        // In Recent at once, as not delivered yet: it may never be, and it was copied all the same. An entry with the
        // same content that did arrive stays as it is until this one does.
        if (known == null || !(known.received || known.delivered)) record(clip, received = false, delivered = false)
        pending.set(Pending(clip, copiedAt))
        if (flushPending()) return SendResult.SENT
        ensureRunning()
        onMain { if (_dozing.value) onUserPresent() else running?.reconnectNow() }
        // The connection may have come up in between, and another thread may have been faster to notice.
        return if (flushPending() || lastSent.value == clip.id) SendResult.SENT else SendResult.QUEUED
    }

    /** Sends the waiting clip, if there is one and a connection. Safe to call from any thread, any number of times. */
    private fun flushPending(): Boolean {
        if (macIsPaused) return false // stays queued; its hello on resuming brings us back here
        val next = pending.getAndSet(null) ?: return false
        if (_paused.value) return false
        // By how long it has been waiting, not by when it was copied: the user may well send an old copy now.
        if (next.queuedFor > SynclikoProtocol.LATEST_MAX_AGE_MS) return false
        onItsWay = next // before sending: the acknowledgement can be faster than the next line
        if (running?.send(next.clip) != true) {
            pending.compareAndSet(null, next)
            return false
        }
        lastSent.value = next.clip.id
        return true
    }

    /** The Mac has it. */
    private fun delivered(id: String) {
        confirmed = id to SystemClock.elapsedRealtime()
        val clip = onItsWay?.takeIf { it.clip.id == id }
        if (clip != null) {
            onItsWay = null
            if (clip.copiedAt != 0L) store.handledCopyAt = clip.copiedAt
        }
        if (clip != null && _history.value.none { it.key == id }) return record(clip.clip, received = false)
        scope.launch(historyThread) {
            if (_history.value.none { it.key == id && !it.delivered }) return@launch
            _history.update { list -> list.map { if (it.key == id) it.copy(delivered = true) else it } }
            historyStore.save(_history.value, removed)
        }
    }

    private fun observe(client: SyncClient) {
        scope.launch {
            client.state.collect { state ->
                val wasConnected = _connection.value is SyncClient.State.Connected
                if (!wasConnected && state is SyncClient.State.Connected) connectedAt = SystemClock.elapsedRealtime()
                _connection.value = state
                if (wasConnected != (state is SyncClient.State.Connected)) {
                    runCatching { TileService.requestListeningState(context, ComponentName(context, ClipboardTileService::class.java)) }
                }
                when (state) {
                    is SyncClient.State.Connected -> {
                        _problem.value = ConnectionProblem.NONE
                        nsd.stop()
                        flushPending()
                    }
                    is SyncClient.State.Waiting -> {
                        _problem.value = when (state.problem) {
                            com.syncliko.transport.ConnectionProblem.MAC_FORGOT_PHONE -> ConnectionProblem.MAC_FORGOT_PHONE
                            com.syncliko.transport.ConnectionProblem.MAC_IDENTITY_CHANGED -> ConnectionProblem.MAC_IDENTITY_CHANGED
                            null -> ConnectionProblem.NONE
                        }
                        startDiscovery()
                    }
                    else -> if (_mac.value != null && state !is SyncClient.State.Idle) startDiscovery()
                }
            }
        }
        scope.launch { client.clips.collect(::received) }
        scope.launch {
            client.undelivered.collect { clip ->
                // Queued again with its original age, so a clip that can't get through isn't tried forever.
                val unconfirmed = onItsWay?.takeIf { it.clip.id == clip.id } ?: return@collect
                onItsWay = null
                pending.compareAndSet(null, unconfirmed)
            }
        }
        scope.launch {
            client.delivered.collect(::delivered)
        }
        scope.launch {
            client.endpoints.collect { endpoints ->
                val mac = _mac.value ?: return@collect
                if (endpoints.isEmpty()) return@collect
                // Keep what the Mac reports plus anything we learned elsewhere.
                val merged = (endpoints + mac.endpoints).distinctBy { it.host to it.port }.take(SyncClient.MAX_ENDPOINTS)
                val updated = mac.copy(endpoints = merged)
                // Not if the user unpaired or changed the Mac in the meantime.
                if (updated != mac && _mac.compareAndSet(mac, updated)) store.pairedMac = updated
            }
        }
        scope.launch {
            client.latestRequests.collect {
                val clip = lastLocal?.takeIf { it.header.origin == store.deviceId } ?: return@collect
                if (!_paused.value && System.currentTimeMillis() - clip.header.createdAt < SynclikoProtocol.LATEST_MAX_AGE_MS) {
                    client.send(clip)
                }
            }
        }
    }

    private fun received(clip: Clip) {
        if (_paused.value) return
        // Offered again after a reconnect, or our own clip coming back: applying it would undo whatever was copied since.
        if (clip.header.origin == store.deviceId || clip.id in receivedIds) return
        receivedIds.addLast(clip.id)
        while (receivedIds.size > 32) receivedIds.removeFirst()
        if (echo.shouldSuppress(clip.header.sha256)) return
        if (isOlderThanOurs(clip)) {
            // Both sides copied something while apart. The newer copy wins on both; this one only goes to Recent.
            record(clip, received = true)
            return
        }
        capture.noteOwnWrite(clip.header.sha256)
        if (clipboard.write(clip)) {
            echo.note(clip.header.sha256)
            lastLocal = clip
        }
        record(clip, received = true)
        runCatching { receiveLock.release() }
    }

    /**
     * Whether what the Mac brings along right after reconnecting was copied before our own newest copy. Only then:
     * the clocks of two devices are good enough to order copies minutes apart, not seconds.
     */
    private fun isOlderThanOurs(clip: Clip): Boolean {
        // Big clips arrive later than they were offered: allow for a slow link.
        if (SystemClock.elapsedRealtime() - connectedAt > CATCH_UP_MS + clip.content.size / CATCH_UP_BYTES_PER_MS) return false
        val ours = lastLocal?.header?.takeIf { it.origin == store.deviceId } ?: return false
        // The Mac had ours before we lost touch, so this was copied after it, whatever the clocks say.
        if (confirmed?.let { (id, at) -> id == ours.id && at < connectedAt } == true) return false
        return clip.header.createdAt < ours.createdAt
    }

    // endregion

    // region Recent

    private fun record(clip: Clip, received: Boolean, delivered: Boolean = true) {
        scope.launch(historyThread) {
            // The content first: an item in the list can always be opened.
            if (!historyStore.put(clip)) return@launch
            val item = HistoryItem.of(clip, received, delivered)
            _history.update { list ->
                val pinned = list.any { it.pinned && it.header.sha256 == clip.header.sha256 }
                val alreadyDelivered = list.any { it.key == item.key && it.delivered }
                trim(listOf(item.copy(pinned = pinned, delivered = delivered || alreadyDelivered)) + list.filter { it.header.sha256 != clip.header.sha256 })
            }
            historyStore.save(_history.value, removed)
        }
    }

    /** Drops the oldest clips past the limits; pinned ones stay. */
    private fun trim(items: List<HistoryItem>): List<HistoryItem> {
        var count = 0
        var bytes = 0L
        return items.filter { item ->
            if (item.pinned) return@filter true
            count++
            bytes += item.header.size
            count <= HISTORY_LIMIT && (count == 1 || bytes <= HISTORY_MAX_BYTES)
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
        // Deleting a copy that hasn't left yet means not sending it either.
        dropQueued { clip -> batch.any { it.key == clip.id && !it.delivered } }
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
     * Copies a history entry back to the clipboard and to the Mac. [onResult] gets whether it's on the clipboard,
     * and what happened to it on the way to the Mac.
     */
    fun restore(item: HistoryItem, onResult: (copied: Boolean, SendResult) -> Unit) {
        scope.launch(Dispatchers.IO) {
            val stored = historyStore.clip(item)
            val clip = stored?.let { Clip.make(it.kind, it.header.mime, it.content, store.deviceId, sensitive = it.header.sensitive) }
            if (clip != null) capture.noteOwnWrite(clip.header.sha256)
            val copied = clip != null && clipboard.write(clip)
            echo.reset()
            val result = if (clip == null) SendResult.NOTHING else send(clip, force = true)
            withContext(Dispatchers.Main) { onResult(copied, result) }
        }
    }

    // endregion

    /**
     * Without the foreground service there's no status notification to carry problems the user must
     * fix (the Mac forgot this phone, its identity changed), so post a regular one for those.
     */
    private fun showProblemAlert(problem: ConnectionProblem) {
        val nm = context.getSystemService(NotificationManager::class.java)
        if (problem == ConnectionProblem.NONE) {
            nm.cancel(ALERT_ID)
            return
        }
        nm.createNotificationChannel(
            NotificationChannel(ALERT_CHANNEL, context.getString(R.string.alert_channel), NotificationManager.IMPORTANCE_DEFAULT),
        )
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val notification = NotificationCompat.Builder(context, ALERT_CHANNEL)
            .setSmallIcon(R.drawable.ic_tile)
            .setContentTitle(context.getString(R.string.alert_title, _mac.value?.name ?: "Mac"))
            .setContentText(context.getString(R.string.notif_problem))
            .setColor(BRAND_COLOR)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        runCatching { nm.notify(ALERT_ID, notification) }
    }

    private companion object {
        const val TAG = "Syncliko"
        const val ALERT_CHANNEL = "alerts"
        const val ALERT_ID = 2
        const val SCREEN_OFF_GRACE_MS = 30_000L
        const val HISTORY_LIMIT = 30
        const val HISTORY_MAX_BYTES = 200L * 1_048_576
        const val KEYSTORE_RETRY_MS = 5_000L
        const val KEYSTORE_MAX_RETRY_MS = 10 * 60_000L
        const val KEYSTORE_GIVE_UP_MS = 60_000L
        const val CONNECT_PATIENCE_MS = 2_000L
        const val CATCH_UP_MS = 5_000L
        const val CATCH_UP_BYTES_PER_MS = 100
        const val SEND_ON_OPEN_MAX_AGE_MS = 10 * 60_000L
        /** Longer than the longest snackbar (10 s). */
        const val UNDO_MS = 15_000L
    }
}

/**
 * Suppresses echoes (content we just sent or received coming back) for a short window only, so a
 * deliberate re-copy of the same text later still syncs.
 */
private class EchoGuard {
    @Volatile private var hash: String? = null
    @Volatile private var at = 0L

    fun shouldSuppress(h: String) = h == hash && SystemClock.elapsedRealtime() - at < 15_000
    fun note(h: String) {
        hash = h
        at = SystemClock.elapsedRealtime()
    }
    fun reset() {
        hash = null
    }
}
