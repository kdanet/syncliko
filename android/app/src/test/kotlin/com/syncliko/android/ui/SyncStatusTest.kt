package com.syncliko.android.ui

import com.syncliko.android.sync.ConnectionProblem
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.Hello
import com.syncliko.protocol.Platform
import com.syncliko.transport.HostPort
import com.syncliko.transport.SyncClient.State
import org.junit.Assert.assertEquals
import org.junit.Test

class SyncStatusTest {
    private fun connected(paused: Boolean? = null) =
        State.Connected(Hello("1", "mac", "Mac", paused, Platform.MACOS), HostPort("h", 1, Endpoint.Kind.LAN))

    private fun status(state: State, paused: Boolean = false, problem: ConnectionProblem = ConnectionProblem.NONE) = syncStatus(state, paused, problem)

    /** The client goes back and forth between Connecting and Waiting while the Mac is away; the card must not. */
    @Test
    fun retriesLookLikeOneOfflineState() {
        assertEquals(SyncStatus.CONNECTING, status(State.Connecting(1)))
        for (state in listOf(State.Waiting(500, null), State.Connecting(2), State.Waiting(1000, null), State.Connecting(3))) {
            assertEquals(SyncStatus.OFFLINE, status(state))
        }
    }

    @Test
    fun pausesAndProblems() {
        assertEquals(SyncStatus.CONNECTED, status(connected()))
        assertEquals(SyncStatus.PAUSED, status(connected(), paused = true))
        assertEquals(SyncStatus.PAUSED_ON_MAC, status(connected(paused = true)))
        assertEquals(SyncStatus.NEEDS_PAIRING, status(State.Waiting(1, null), problem = ConnectionProblem.MAC_FORGOT_PHONE))
    }
}
