package com.syncliko.network

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger

/** Calls a device at all its addresses, the likely ones first, 200 ms apart. The first finished handshake wins; the others hang up. */
internal class Race(private val identity: Identity, private val places: List<Endpoint>, private val expected: Id?) {
    private val sockets = places.map { Socket() }

    /** Why the last address failed. */
    @Volatile var problem = "no address"
        private set

    /** Ends it at once; [run] returns null then. */
    fun cancel() = sockets.forEach { runCatching { it.close() } }

    suspend fun run(scope: CoroutineScope): Pair<Secured, Endpoint>? {
        val winner = CompletableDeferred<Pair<Secured, Endpoint>?>()
        val left = AtomicInteger(places.size)
        if (places.isEmpty()) return null
        places.forEachIndexed { i, place ->
            scope.launch(Dispatchers.IO) {
                delay(200L * i)
                try {
                    val secured = Tls.connect(identity, sockets[i], place.host, place.port, expected)
                    if (winner.complete(secured to place)) sockets.forEachIndexed { j, s -> if (j != i) runCatching { s.close() } } else secured.abort()
                } catch (e: Exception) {
                    if (!winner.isCompleted) problem = "$place: ${e.message ?: e.javaClass.simpleName}"
                    if (left.decrementAndGet() == 0) winner.complete(null)
                }
            }
        }
        // Each step has a limit of its own, but somebody who sends a byte now and then would never reach it.
        withTimeoutOrNull(200L * places.size + LIMIT_MS) { winner.await() }
        if (winner.complete(null)) { problem = "too slow"; cancel() }
        return winner.await()
    }

    private companion object { const val LIMIT_MS = 15_000L }
}
