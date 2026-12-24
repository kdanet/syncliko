package com.syncliko.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.width
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.syncliko.android.R
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.MacState
import com.syncliko.android.sync.MacStatus
import com.syncliko.android.sync.status
import com.syncliko.protocol.Endpoint
import com.syncliko.transport.SyncClient

/** How one Mac is doing, for lists of several. That one isn't here is normal, not a fault. */
@Composable
fun shortStatus(state: MacState): String = stringResource(
    when (state.status) {
        MacStatus.CONNECTED -> {
            val connection = state.connection as? SyncClient.State.Connected
            if (connection?.endpoint?.kind == Endpoint.Kind.TAILSCALE) R.string.mac_via_tailscale else R.string.mac_via_wifi
        }
        MacStatus.PAUSED_THERE -> R.string.mac_paused
        MacStatus.CONNECTING -> R.string.status_connecting
        MacStatus.AWAY -> R.string.mac_away
        MacStatus.NEEDS_PAIRING -> R.string.mac_needs_pairing
        MacStatus.OFF -> R.string.mac_off
    },
)

/**
 * Several Macs, each with its state, on a card whose texts are in [color]. Whatever can be done about one is right there: pair
 * again, or with [switches] turn it on.
 */
@Composable
fun MacList(controller: Controller, macs: List<MacState>, color: Color, online: Color, switches: Boolean = false) {
    val variant = color.copy(alpha = 0.8f)
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        for (state in macs) {
            Row(Modifier.fillMaxWidth().heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                StatusDot(if (state.status == MacStatus.CONNECTED) online else color.copy(alpha = 0.35f), pulsing = false, size = 8.dp)
                Spacer(Modifier.width(12.dp))
                Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}) {
                    Text(state.label, color = color, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(shortStatus(state), color = variant, style = MaterialTheme.typography.bodyMedium)
                }
                Spacer(Modifier.width(8.dp))
                when {
                    switches -> Switch(
                        checked = state.mac.enabled,
                        onCheckedChange = { controller.setEnabled(state.id, it) },
                        modifier = Modifier.semantics { contentDescription = state.label },
                    )
                    state.status == MacStatus.NEEDS_PAIRING -> TextButton(
                        onClick = { controller.startAdding(replacing = state) },
                        colors = ButtonDefaults.textButtonColors(contentColor = color),
                    ) { Text(stringResource(R.string.action_pair_again)) }
                }
            }
        }
    }
}
