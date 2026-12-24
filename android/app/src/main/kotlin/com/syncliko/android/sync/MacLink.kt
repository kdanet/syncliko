package com.syncliko.android.sync

import com.syncliko.transport.SyncClient
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.launch

/** The connection to one paired Mac, and what that Mac still has to get. */
class MacLink(
    val id: String,
    val client: SyncClient,
    val outbox: Outbox,
    /** For everything that listens to [client]; ends with the link. */
    private val scope: CoroutineScope,
) {
    /** Asked of the client itself: [MacState.connection] follows it with a delay. */
    val isConnected: Boolean get() = client.state.value is SyncClient.State.Connected

    fun <T> onEach(events: Flow<T>, action: (T) -> Unit) {
        scope.launch { events.collect { action(it) } }
    }

    fun close() {
        client.stop()
        scope.cancel()
    }
}
