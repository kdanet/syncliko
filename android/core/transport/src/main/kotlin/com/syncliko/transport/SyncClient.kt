package com.syncliko.transport

import com.syncliko.protocol.Clip
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Feature
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Message
import com.syncliko.protocol.PairRequest
import com.syncliko.protocol.PairResult
import com.syncliko.protocol.PairingInvite
import com.syncliko.protocol.ProtocolError
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.protocol.base64UrlEncode
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.isActive
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.supervisorScope
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import java.io.IOException
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLSocket
import kotlin.random.Random

data class HostPort(val host: String, val port: Int, val kind: Endpoint.Kind) {
    override fun toString() = "$host:$port ($kind)"
    internal fun isSameAddress(other: HostPort) = host == other.host && port == other.port
}

/** A paired Mac as remembered by the phone. */
data class MacTarget(
    val deviceId: String,
    val name: String,
    val fingerprint: ByteArray,
    val endpoints: List<HostPort>,
) {
    override fun equals(other: Any?) =
        other is MacTarget && deviceId == other.deviceId && name == other.name && fingerprint.contentEquals(other.fingerprint) && endpoints == other.endpoints
    override fun hashCode() = deviceId.hashCode()
}

sealed interface PairOutcome {
    data class Paired(val target: MacTarget) : PairOutcome
    /** [detail] is for the log only. */
    data class Failed(val reason: PairFailure, val detail: String? = null) : PairOutcome
}

enum class PairFailure {
    /** No address in the invite answered. */
    UNREACHABLE,
    /** Something answered with a certificate other than the one in the code. */
    WRONG_CERTIFICATE,
    /** The code is older than 5 minutes or was used already. */
    EXPIRED,
    /** A Mac with Syncliko 0.3 still has this phone in its list and doesn't pair with it a second time. */
    ALREADY_KNOWN,
    /** The user clicked Decline on the Mac. */
    REJECTED,
    /** Nobody confirmed on the Mac in time. */
    NOT_CONFIRMED,
    CONNECTION_LOST,
}

/** Why connecting fails, when it's something the user can fix by pairing again. */
enum class ConnectionProblem { MAC_FORGOT_PHONE, MAC_IDENTITY_CHANGED }

/**
 * Keeps one connection to the paired Mac alive: races all known endpoints ("happy eyeballs"),
 * reconnects with exponential backoff, and exposes received clips as flows.
 */
class SyncClient(
    private val identity: DeviceIdentity,
    hello: Hello,
    private val scope: CoroutineScope,
    /** Extra endpoints found at connect time, e.g. Bonjour/NSD results. */
    private val discover: suspend () -> List<HostPort> = { emptyList() },
    /** Clock that keeps running in deep sleep (Android: SystemClock.elapsedRealtime). */
    private val clock: () -> Long = System::currentTimeMillis,
    /** Called on every incoming frame (lets the app hold a short wake lock while data arrives). */
    private val onFrame: () -> Unit = {},
    /** Where files from the Mac go. Without it the Mac is told that this phone doesn't take any. */
    fileSinks: FileSinks? = null,
    /**
     * Whether a fingerprint belongs to another Mac this phone is paired with. An address where that one answers says
     * nothing about our Mac, so it's only dropped (see [foreignEndpoints]). Called from a background thread.
     */
    private val isAnotherMac: (ByteArray) -> Boolean = { false },
) {
    sealed interface State {
        data object Idle : State
        data class Connecting(val attempt: Int) : State
        data class Connected(val peer: Hello, val endpoint: HostPort) : State
        data class Waiting(val retryInMs: Long, val error: String?, val problem: ConnectionProblem? = null) : State
    }

    @Volatile private var hello = if (fileSinks == null) hello else hello.copy(features = hello.features.orEmpty() + Feature.FILES)

    /** Files in both directions. They outlive connections, [stop] and [start]. Null without [FileSinks]. */
    val files: FileTransfers? = fileSinks?.let { FileTransfers(it, scope, clock, paused = hello.paused == true) }

    private val _state = MutableStateFlow<State>(State.Idle)
    val state: StateFlow<State> = _state.asStateFlow()

    private val _clips = MutableSharedFlow<Clip>(extraBufferCapacity = 16)
    val clips: SharedFlow<Clip> = _clips.asSharedFlow()

    private val _endpoints = MutableSharedFlow<List<HostPort>>(replay = 1, extraBufferCapacity = 4)
    /** Endpoint list pushed by the Mac (persist it so Tailscale works without Bonjour). */
    val endpoints: SharedFlow<List<HostPort>> = _endpoints.asSharedFlow()

    private val _foreignEndpoints = MutableSharedFlow<HostPort>(extraBufferCapacity = MAX_ENDPOINTS)
    /** An address of this Mac where another paired Mac answers now. This client has dropped it; forget it, too. */
    val foreignEndpoints: SharedFlow<HostPort> = _foreignEndpoints.asSharedFlow()

    private val _undelivered = MutableSharedFlow<Clip>(extraBufferCapacity = 4)
    /** A clip we sent that the Mac never acknowledged before the connection dropped (re-send it). */
    val undelivered: SharedFlow<Clip> = _undelivered.asSharedFlow()
    /** The last clip sent and not acknowledged yet. Older ones don't matter: the newest copy wins. */
    private val inFlight = AtomicReference<Clip?>(null)

    private val _delivered = MutableSharedFlow<String>(extraBufferCapacity = 64)
    /** Ids of our clips the Mac confirmed. Until then "sent" only means "on its way". */
    val delivered: SharedFlow<String> = _delivered.asSharedFlow()

    private val _latestRequests = MutableSharedFlow<Unit>(extraBufferCapacity = 4)
    /** The Mac asked for our most recent clip (sent after it reconnects). */
    val latestRequests: SharedFlow<Unit> = _latestRequests.asSharedFlow()

    @Volatile private var session: Session? = null
    @Volatile private var target: MacTarget? = null
    @Volatile private var lastGood: HostPort? = null
    private var loop: Job? = null
    private val oneLoop = Mutex()
    private val wake = Channel<Unit>(Channel.CONFLATED)

    @Synchronized
    fun start(target: MacTarget) {
        val previous = this.target
        if (previous != null && !previous.fingerprint.contentEquals(target.fingerprint)) {
            // Another Mac: the open connection and the address that worked belong to the old one.
            stop()
            files?.discard()
            lastGood = null
        }
        this.target = target
        if (loop?.isActive == true) {
            reconnectNow()
            return
        }
        // One that was just stopped still has to clean up after itself.
        loop = scope.launch(Dispatchers.IO) { oneLoop.withLock { runLoop() } }
    }

    @Synchronized
    fun stop() {
        loop?.cancel()
        session?.close("stopped")
        session = null
        _state.value = State.Idle
    }

    /** What the loop changes, it changes with this: [stop] may be called at any moment, and has the last word. */
    private suspend inline fun unlessStopped(change: () -> Unit) {
        val job = currentCoroutineContext().job
        synchronized(this) { if (job.isActive) change() }
    }

    /** Drop the current connection (e.g. its network went away); the loop reconnects right away. */
    fun dropConnection(reason: String) {
        session?.close(reason)
        reconnectNow()
    }

    /**
     * Verify the connection after the phone wakes up, the network changes or before sending: if nothing
     * arrived for [staleMs], ping and require a pong, otherwise reconnect. A half-open socket after a
     * Wi-Fi roam or the Mac sleeping can otherwise look "connected" for minutes.
     */
    suspend fun ensureAlive(staleMs: Long = 60_000) {
        val s = session ?: run { reconnectNow(); return }
        if (clock() - s.lastReceivedAt > staleMs && !s.probe()) reconnectNow()
    }

    /** Skip the backoff delay (network changed, app opened, …). */
    fun reconnectNow() {
        wake.trySend(Unit)
    }

    /** Sends a clip if connected. Returns false when offline, or when syncing is paused on the Mac. */
    fun send(clip: Clip): Boolean {
        val s = session ?: return false
        val connected = _state.value as? State.Connected ?: return false
        if (connected.peer.paused == true) return false
        // Noted before sending: the ack can arrive before this function returns.
        val previous = inFlight.getAndSet(clip)
        if (s.send(clip)) return true
        inFlight.compareAndSet(clip, previous)
        return false
    }

    /** The key by which this phone is known in networks (see [Hello.netKey]). A Mac that knows what to do with it answers with its own. */
    fun setNetKey(netKey: String?) {
        if (hello.netKey == netKey) return
        hello = hello.copy(netKey = netKey)
        if (_state.value is State.Connected) session?.send(Message.HelloMsg(hello))
    }

    /** Tells the Mac whether this phone takes clips right now, so it doesn't report copies as delivered. */
    fun setPaused(paused: Boolean) {
        if ((hello.paused ?: false) == paused) return
        hello = hello.copy(paused = paused)
        files?.setPaused(paused)
        if (_state.value is State.Connected) session?.send(Message.HelloMsg(hello))
    }

    fun requestLatest() {
        session?.let { s -> runCatching { s.send(Message.RequestLatest) } }
    }

    private suspend fun runLoop() {
        var attempt = 0
        var backoff = MIN_BACKOFF_MS
        while (scope.isActive) {
            attempt++
            unlessStopped { _state.value = State.Connecting(attempt) }
            var error: String? = null
            var problem: ConnectionProblem? = null
            // Failures that can't fix themselves are retried rarely instead of waking the radio every 30 s;
            // the user can still reconnect from the app.
            var fatal = false
            var opened: Session? = null
            try {
                val (socket, endpoint) = connect()
                val s = Session(socket, scope, clock, onFrame)
                opened = s
                unlessStopped { session = s }
                val introduction = hello
                s.send(Message.HelloMsg(introduction))
                val startedAt = clock()
                val (connected, closeReason) = runSession(s, endpoint, introduction)
                if (connected) {
                    attempt = 0
                    // A connection that dies right after it's made must not turn into a reconnect storm.
                    if (clock() - startedAt > STABLE_MS) backoff = MIN_BACKOFF_MS
                } else {
                    // Closed before the hello exchange: with TLS 1.3 the Mac rejects an unknown client
                    // certificate only after the handshake, so its alert surfaces here.
                    error = closeReason ?: "closed before hello"
                    if (isRejection(error)) {
                        problem = ConnectionProblem.MAC_FORGOT_PHONE
                        fatal = true
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                error = e.message ?: e.javaClass.simpleName
                if (e.isPinMismatch()) {
                    // One stale address may simply belong to another Mac now. It's the Mac itself that changed when
                    // every address says so, or when nothing better turns up for a while.
                    fatal = (e as? RaceFailedException)?.allMismatched ?: true
                    if (fatal || attempt >= 3) problem = ConnectionProblem.MAC_IDENTITY_CHANGED
                } else if (isRejection(error)) {
                    problem = ConnectionProblem.MAC_FORGOT_PHONE
                    fatal = true
                }
            } finally {
                opened?.let {
                    it.close()
                    files?.detach(it)
                    synchronized(this) { if (session === it) session = null }
                }
                // A clip the Mac didn't acknowledge goes back to the app to be re-sent.
                inFlight.getAndSet(null)?.let { _undelivered.tryEmit(it) }
            }
            val base = if (fatal) FATAL_BACKOFF_MS else backoff
            val waitMs = base + (base * 0.2 * (Random.nextDouble() * 2 - 1)).toLong()
            unlessStopped { _state.value = State.Waiting(waitMs, error, problem) }
            withTimeoutOrNull(waitMs) { wake.receive() }
            backoff = if (fatal) MIN_BACKOFF_MS else (backoff * 2).coerceAtMost(MAX_BACKOFF_MS)
        }
    }

    private fun isRejection(reason: String): Boolean {
        val r = reason.lowercase()
        return "unauthorized" in r || "certificate" in r || ("alert" in r && "close" !in r)
    }

    /** Everywhere the Mac might be, best guess first. */
    private suspend fun candidates(): List<HostPort> {
        val target = target ?: return emptyList()
        // The Mac may have moved back to its usual port. Bonjour tells on the local network, but not over Tailscale.
        val usualPort = target.endpoints.filter { it.kind == Endpoint.Kind.TAILSCALE && it.port != SynclikoProtocol.DEFAULT_PORT }
            .map { it.copy(port = SynclikoProtocol.DEFAULT_PORT) }.take(2)
        return (listOfNotNull(lastGood) + discover() + target.endpoints + usualPort).distinctBy { it.host to it.port }
    }

    /**
     * Races all candidates. If an address turns up meanwhile (Bonjour found the Mac, the network changed), starts over
     * with it instead of waiting for the old ones to time out.
     */
    private suspend fun connect(): Pair<SSLSocket, HostPort> = supervisorScope {
        var known = candidates()
        var attempt = async { raceTo(known) }
        var woken = false
        while (true) {
            val connected = try {
                select<Pair<SSLSocket, HostPort>?> {
                    attempt.onAwait { it }
                    wake.onReceive { null }
                }
            } catch (e: IOException) {
                // Someone asked to reconnect while this attempt was running, maybe because the network just came
                // back. Its failure says nothing about now, so the next one doesn't wait.
                if (woken) wake.trySend(Unit)
                throw e
            }
            if (connected != null) return@supervisorScope connected
            woken = true
            val current = candidates()
            val fresh = current.filter { c -> known.none { it.isSameAddress(c) } }
            if (fresh.isEmpty()) continue
            attempt.cancel()
            known = fresh + current.filter { it !in fresh }
            attempt = async { raceTo(known) }
        }
        @Suppress("UNREACHABLE_CODE")
        awaitCancellation()
    }

    private suspend fun raceTo(candidates: List<HostPort>): Pair<SSLSocket, HostPort> {
        val fingerprint = requireNotNull(target).fingerprint
        return race(scope, identity, candidates, fingerprint) { address, presented ->
            isAnotherMac(presented).also { if (it) dropEndpoint(address, fingerprint) }
        }
    }

    @Synchronized
    private fun dropEndpoint(address: HostPort, fingerprint: ByteArray) {
        // An attempt may still be running after start() moved on to another Mac: that one's addresses stay.
        val current = target?.takeIf { it.fingerprint.contentEquals(fingerprint) } ?: return
        target = current.copy(endpoints = current.endpoints.filterNot { it.isSameAddress(address) })
        if (lastGood?.isSameAddress(address) == true) lastGood = null
        _foreignEndpoints.tryEmit(address)
    }

    /** Pumps events until the session closes. Returns whether the hello exchange completed, and why it closed. */
    private suspend fun runSession(s: Session, endpoint: HostPort, introduction: Hello): Pair<Boolean, String?> {
        var connected = false
        var closeReason: String? = null
        s.events.collect { event ->
            when (event) {
                is Session.Event.ClipReceived -> _clips.emit(event.clip)
                is Session.Event.Received -> when (val m = event.message) {
                    is Message.HelloMsg -> {
                        if (m.hello.protocolVersion != SynclikoProtocol.VERSION) {
                            s.close("incompatible protocol version ${m.hello.protocolVersion}")
                            return@collect
                        }
                        val first = !connected
                        connected = true
                        unlessStopped {
                            lastGood = endpoint
                            _state.value = State.Connected(m.hello, endpoint)
                        }
                        if (first) files?.attach(s, m.hello) else files?.peerChanged(s, m.hello)
                        // Fetch a clip copied on the Mac while we were offline. (A later hello only updates its state.)
                        if (first) {
                            // Paused or resumed while the connection was being made: setPaused didn't send it then.
                            if (hello != introduction) s.send(Message.HelloMsg(hello))
                            s.send(Message.RequestLatest)
                        }
                    }
                    is Message.EndpointsMsg -> {
                        val endpoints = m.endpoints.endpoints.map { HostPort(it.host, it.port, it.kind) }
                        // For the next reconnect of this very loop, too: the phone may leave Wi-Fi in a minute.
                        unlessStopped { target = target?.let { t -> t.copy(endpoints = (endpoints + t.endpoints).distinctBy { it.host to it.port }.take(MAX_ENDPOINTS)) } }
                        _endpoints.emit(endpoints)
                    }
                    Message.RequestLatest -> _latestRequests.emit(Unit)
                    is Message.AckMsg -> {
                        inFlight.get()?.let { if (it.id == m.ack.id) inFlight.compareAndSet(it, null) }
                        _delivered.emit(m.ack.id)
                    }
                    is Message.FileOfferMsg, is Message.FileAcceptMsg, is Message.FileChunkMsg, is Message.FileEndMsg,
                    is Message.FileProgressMsg, is Message.FileDoneMsg, is Message.FileCancelMsg -> files?.received(s, m)
                    is Message.ErrorMsg -> if (m.error.code == ProtocolError.Code.UNAUTHORIZED) {
                        // The Mac hangs up right after saying this. Whichever is noticed first, this is the reason.
                        closeReason = "unauthorized: Mac doesn't trust this certificate"
                        s.close(closeReason)
                    }
                    else -> Unit
                }
                is Session.Event.Closed -> closeReason = closeReason ?: event.reason
            }
        }
        return connected to closeReason
    }

    companion object {
        const val MAX_ENDPOINTS = 8
        private const val MIN_BACKOFF_MS = 500L
        private const val MAX_BACKOFF_MS = 30_000L
        private const val FATAL_BACKOFF_MS = 15 * 60_000L
        private const val STABLE_MS = 10_000L
        private const val REFUSAL_MS = 700L

        /** Neither a result nor a failure: the Mac hung up. */
        private class Reply(val result: PairResult?, val failure: PairFailure?, val detail: String?)

        /**
         * Pairs with the Mac from a scanned invite. Suspends until the user confirms on the Mac
         * (up to [confirmTimeoutMs]).
         */
        suspend fun pair(
            identity: DeviceIdentity,
            hello: Hello,
            invite: PairingInvite,
            scope: CoroutineScope,
            confirmTimeoutMs: Long = 120_000,
            onWaitingForConfirmation: () -> Unit = {},
        ): PairOutcome {
            val candidates = invite.hosts.map { HostPort(it, invite.port, if (it.startsWith("100.") || it.endsWith(".ts.net")) Endpoint.Kind.TAILSCALE else Endpoint.Kind.LAN) }
            val (socket, endpoint) = try {
                race(scope, identity, candidates, invite.fingerprint)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                return PairOutcome.Failed(when {
                    e.isPinMismatch() -> PairFailure.WRONG_CERTIFICATE
                    (e as? RaceFailedException)?.wasRefused == true -> PairFailure.EXPIRED
                    else -> PairFailure.UNREACHABLE
                }, e.message)
            }
            val session = Session(socket, scope)
            var pending: Deferred<Reply>? = null
            try {
                session.send(Message.PairRequestMsg(PairRequest(hello.deviceId, hello.deviceName, hello.platform, base64UrlEncode(invite.token))))
                val reply = session.events.mapNotNull { event ->
                    when (event) {
                        is Session.Event.Received -> when (val m = event.message) {
                            is Message.PairResultMsg -> Reply(m.result, if (m.result.accepted) null else PairFailure.REJECTED, m.result.reason)
                            is Message.ErrorMsg -> Reply(null, when (m.error.code) {
                                ProtocolError.Code.BAD_TOKEN, ProtocolError.Code.PAIRING_CLOSED -> PairFailure.EXPIRED
                                ProtocolError.Code.UNAUTHORIZED -> PairFailure.ALREADY_KNOWN
                                else -> PairFailure.CONNECTION_LOST
                            }, m.error.message)
                            else -> null
                        }
                        is Session.Event.Closed -> Reply(null, null, event.reason)
                        else -> null
                    }
                }
                // Without an open pairing window the Mac refuses our certificate. With TLS 1.3 we learn that only after
                // the handshake, as a closed connection, so give it a moment before asking the user to compare codes.
                val answers = scope.async { reply.first() }.also { pending = it }
                val early = withTimeoutOrNull(REFUSAL_MS) { answers.await() }
                if (early != null && early.result == null && early.failure == null) return PairOutcome.Failed(PairFailure.EXPIRED, early.detail)
                if (early == null) onWaitingForConfirmation()
                val answer = early ?: withTimeoutOrNull(confirmTimeoutMs) { answers.await() } ?: return PairOutcome.Failed(PairFailure.NOT_CONFIRMED)
                val result = answer.result?.takeIf { it.accepted } ?: return PairOutcome.Failed(answer.failure ?: PairFailure.CONNECTION_LOST, answer.detail)
                val hosts = (listOf(endpoint) + candidates).distinct()
                return PairOutcome.Paired(MacTarget(invite.deviceId, result.deviceName.ifEmpty { invite.deviceName }, invite.fingerprint, hosts))
            } finally {
                pending?.cancel()
                session.close("pairing done")
            }
        }

        /** Connects to all candidates (staggered by 250 ms); the first completed TLS handshake wins. */
        @OptIn(ExperimentalCoroutinesApi::class) // getCompleted, to close a socket nobody will take
        internal suspend fun race(
            scope: CoroutineScope,
            identity: DeviceIdentity,
            candidates: List<HostPort>,
            fingerprint: ByteArray,
            /** Told who answered instead of our Mac, and says whether that's another one we know. */
            isAnotherMac: (HostPort, ByteArray) -> Boolean = { _, _ -> false },
        ): Pair<SSLSocket, HostPort> {
            if (candidates.isEmpty()) throw IOException("no known address for the Mac")
            val winner = CompletableDeferred<Pair<SSLSocket, HostPort>>()
            val remaining = AtomicInteger(candidates.size)
            val errors = ConcurrentLinkedQueue<Exception>()
            candidates.forEachIndexed { index, candidate ->
                scope.launch(Dispatchers.IO) {
                    delay(index * 250L)
                    if (winner.isCompleted) return@launch
                    try {
                        val socket = Tls.connect(identity, candidate.host, candidate.port, fingerprint)
                        if (!winner.complete(socket to candidate)) runCatching { socket.close() }
                    } catch (e: Exception) {
                        val presented = e.pinMismatch()?.fingerprint
                        errors += if (presented != null && isAnotherMac(candidate, presented)) IOException("$candidate is another Mac now") else e
                        if (remaining.decrementAndGet() == 0) winner.completeExceptionally(RaceFailedException(errors.toList()))
                    }
                }
            }
            try {
                return winner.await()
            } catch (e: CancellationException) {
                // Attempts still running find the race closed and close their sockets; one that already won is ours.
                winner.cancel()
                runCatching { winner.getCompleted().first.close() }
                throw e
            }
        }
    }
}

/** Every address failed; [errors] says how. */
internal class RaceFailedException(errors: List<Exception>) :
    IOException(errors.joinToString("; ") { it.message ?: it.javaClass.simpleName }, errors.firstOrNull { it.isPinMismatch() } ?: errors.firstOrNull()) {
    val wasRefused = errors.any { it is RefusedException }
    val allMismatched = errors.isNotEmpty() && errors.all { it.isPinMismatch() }
}

/** True if this exception (or any cause, e.g. inside SSLHandshakeException) is a pin mismatch. */
fun Throwable.isPinMismatch(): Boolean = pinMismatch() != null

internal fun Throwable.pinMismatch(): PinMismatchException? = generateSequence(this) { it.cause }.firstNotNullOfOrNull { it as? PinMismatchException }
