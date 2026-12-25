package com.syncliko.android.ui

import android.content.Context
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.syncliko.android.R
import com.syncliko.android.core.NetDevice
import com.syncliko.android.sync.Circle
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.DeviceState
import com.syncliko.android.sync.DeviceStatus
import com.syncliko.android.sync.suspects
import com.syncliko.network.Refused

/** What a device in a network is, how it's doing, and what can be done about it. */
@Composable
fun NetDeviceCard(controller: Controller, state: DeviceState, devices: List<DeviceState>, paused: Boolean, modifier: Modifier) {
    val device = state.net?.device ?: return
    val feedback = LocalFeedback.current
    // Saved, or the answer to the screen lock would get lost if the phone is turned meanwhile.
    var isRemoving by rememberSaveable { mutableStateOf(false) }
    val isLost = state.status == DeviceStatus.NEEDS_PAIRING
    val status = when {
        paused && state.enabled -> stringResource(R.string.status_paused)
        state.status == DeviceStatus.AWAY && state.net.seen > 0 -> stringResource(R.string.device_seen, timeAgo(state.net.seen, System.currentTimeMillis()))
        else -> shortStatus(state)
    }
    SectionCard(modifier) {
        // The only device needs no switch: pausing does the same.
        if (!isLost && (devices.size > 1 || !state.enabled)) {
            SwitchRow(state.label, status, state.enabled) { controller.setEnabled(state.id, it) }
        } else {
            Column {
                Text(state.label, style = MaterialTheme.typography.bodyLarge)
                Text(status, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        if (isLost) Button(onClick = { controller.startAdding(replacing = state) }) { Text(stringResource(R.string.action_pair_again)) }
        val about = listOfNotNull(
            stringResource(R.string.device_limited).takeIf { state.limited },
            addedBy(controller, device),
        )
        if (about.isNotEmpty() && !isLost) {
            Text(about.joinToString("\n"), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (state.limited && state.enabled && !isLost) {
            FilledTonalButton(onClick = { controller.sendClipboardTo(state.id) { feedback.show(it) } }) { Text(stringResource(R.string.action_send_clipboard)) }
        }
        if (state.addresses.isNotEmpty()) {
            HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f))
            Addresses(state)
        }
        TextButton(
            onClick = { isRemoving = true },
            colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
        ) { Text(stringResource(R.string.remove_device, state.label), maxLines = 1, overflow = TextOverflow.Ellipsis) }
    }
    if (isRemoving) RemoveDialog(controller, state, devices) { isRemoving = false }
}

/** Many phones go by a name their owner has never seen. */
@Composable
private fun addedBy(controller: Controller, device: NetDevice): String? = when {
    device.addedBy == null -> null
    device.adder == controller.store.ownKey -> stringResource(R.string.device_added_here)
    else -> stringResource(R.string.device_added_by, device.addedBy)
}

/** Sold and stolen are different things: what a stolen device had added is suspect. */
@Composable
private fun RemoveDialog(controller: Controller, state: DeviceState, devices: List<DeviceState>, onDone: () -> Unit) {
    val context = LocalContext.current
    val messenger = LocalMessenger.current
    val owner = rememberOwnerCheck()
    var isStolen by rememberSaveable { mutableStateOf(false) }
    fun remove(ids: Set<String>) = owner.then {
        onDone()
        controller.remove(ids) { refused, unaware -> messenger.show(removalText(context, refused, unaware)) }
    }
    val nets = state.net?.device?.nets.orEmpty()
    val others = devices.filter { d -> d.id != state.id && d.status != DeviceStatus.NEEDS_PAIRING && d.net?.device?.nets.orEmpty().any { it in nets } }
    // It signs with what it knows. Somebody added or removed on another device in the meantime would be missing.
    val isOutOfTouch = others.filter { !it.isPhone && !it.limited }.let { computers -> computers.isNotEmpty() && computers.none { it.isConnected } }
    if (state.status == DeviceStatus.NEEDS_PAIRING) {
        // This phone is out of that network, so there's nobody to tell.
        AlertDialog(
            onDismissRequest = onDone,
            title = { Text(stringResource(R.string.remove_title, state.label)) },
            confirmButton = { TextButton(onClick = { onDone(); controller.remove(setOf(state.id)) { _, _ -> } }) { Text(stringResource(R.string.action_remove), color = MaterialTheme.colorScheme.error) } },
            dismissButton = { TextButton(onClick = onDone) { Text(stringResource(R.string.action_cancel)) } },
        )
    } else if (!isStolen) {
        AlertDialog(
            onDismissRequest = onDone,
            title = { Text(stringResource(R.string.remove_title, state.label)) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(stringResource(R.string.remove_body), Modifier.padding(bottom = 8.dp))
                    if (isOutOfTouch) Text(stringResource(R.string.remove_out_of_touch), Modifier.padding(bottom = 8.dp))
                    FilledTonalButton(onClick = { remove(setOf(state.id)) }, Modifier.fillMaxWidth().heightIn(min = 48.dp)) { Text(stringResource(R.string.remove_unused)) }
                    OutlinedButton(
                        onClick = { if (others.isEmpty()) remove(setOf(state.id)) else isStolen = true },
                        Modifier.fillMaxWidth().heightIn(min = 48.dp),
                        colors = ButtonDefaults.outlinedButtonColors(contentColor = MaterialTheme.colorScheme.error),
                    ) { Text(stringResource(R.string.remove_lost)) }
                }
            },
            confirmButton = { TextButton(onClick = onDone) { Text(stringResource(R.string.action_cancel)) } },
        )
    } else {
        // What came in through the stolen one has to be ticked by hand.
        var mine by remember { mutableStateOf(others.map { it.id }.toSet() - suspects(state.id, devices)) }
        AlertDialog(
            onDismissRequest = onDone,
            title = { Text(stringResource(R.string.lost_title)) },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text(stringResource(R.string.lost_body), Modifier.padding(bottom = 8.dp))
                    for (other in others) {
                        val isMine = other.id in mine
                        Row(
                            Modifier.fillMaxWidth().clip(MaterialTheme.shapes.small)
                                .toggleable(isMine, role = Role.Checkbox) { mine = if (isMine) mine - other.id else mine + other.id }
                                .heightIn(min = 56.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Checkbox(isMine, onCheckedChange = null)
                            Spacer(Modifier.width(14.dp))
                            Column {
                                Text(other.label, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurface)
                                other.net?.device?.let { addedBy(controller, it) }?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
                            }
                        }
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = { remove(others.map { it.id }.toSet() - mine + state.id) }) {
                    Text(stringResource(R.string.action_remove), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = { TextButton(onClick = onDone) { Text(stringResource(R.string.action_cancel)) } },
        )
    }
}

private fun removalText(context: Context, refused: Refused?, unaware: List<String>): String = refusalText(context, refused)
    ?: if (unaware.isEmpty()) context.getString(R.string.removed_all_know) else context.getString(R.string.removed_unaware, unaware.joinToString(", "))

private fun refusalText(context: Context, refused: Refused?): String? = when (refused) {
    // Somebody else was faster.
    null, Refused.NO_SUCH_DEVICE -> null
    Refused.KEY_FAILED -> context.getString(R.string.pair_error_key)
    Refused.NOT_ALLOWED -> context.getString(R.string.refused_not_allowed)
    Refused.FULL -> context.getString(R.string.refused_full)
}

/** They dropped out together with the device that had added them. */
@Composable
fun OrphansCard(controller: Controller, orphans: List<NetDevice>, modifier: Modifier) {
    val context = LocalContext.current
    val messenger = LocalMessenger.current
    val owner = rememberOwnerCheck()
    SectionCard(modifier) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.orphans_title), style = MaterialTheme.typography.titleMedium)
            Text(stringResource(R.string.orphans_body), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        for (orphan in orphans) {
            IconRow(if (orphan.isPhone) Icons.Rounded.PhoneAndroid else Icons.Rounded.Computer, orphan.name, addedBy(controller, orphan)) {
                TextButton(onClick = {
                    owner.then { controller.adopt(orphan.id) { refused -> refusalText(context, refused)?.let { messenger.show(it) } } }
                }) { Text(stringResource(R.string.orphans_mine)) }
            }
        }
    }
}

/** Hardly ever needed, so out of the way: leaving, and starting over when nothing else helps. */
@Composable
fun NetworkSection(controller: Controller, circles: List<Circle>, modifier: Modifier) {
    val context = LocalContext.current
    val messenger = LocalMessenger.current
    var isOpen by rememberSaveable { mutableStateOf(false) }
    var leaving by remember { mutableStateOf<Circle?>(null) }
    var isStartingOver by remember { mutableStateOf(false) }
    Column(modifier) {
        Row(
            Modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium).heightIn(min = 48.dp).expandable(isOpen) { isOpen = !isOpen }.padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(stringResource(R.string.network_more), style = MaterialTheme.typography.titleSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
            Icon(if (isOpen) Icons.Rounded.ExpandLess else Icons.Rounded.ExpandMore, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (isOpen) SectionCard {
            for (circle in circles) IconlessRow(
                if (circles.size == 1) stringResource(R.string.leave) else stringResource(R.string.leave_named, circle.names.joinToString(", ")),
                stringResource(R.string.leave_sub),
            ) { leaving = circle }
            IconlessRow(stringResource(R.string.start_over), stringResource(R.string.start_over_sub)) { isStartingOver = true }
        }
    }
    leaving?.let { circle ->
        ConfirmDialog(stringResource(R.string.leave_title), stringResource(R.string.leave_body, circle.names.joinToString(", ")), stringResource(R.string.leave_action), onDismiss = { leaving = null }) {
            controller.leave(circle) { refused -> refusalText(context, refused)?.let { messenger.show(it) } }
        }
    }
    if (isStartingOver) {
        ConfirmDialog(stringResource(R.string.start_over_title), stringResource(R.string.start_over_body), stringResource(R.string.start_over_action), onDismiss = { isStartingOver = false }) {
            controller.startOver()
        }
    }
}

@Composable
private fun IconlessRow(title: String, subtitle: String, onClick: () -> Unit) {
    TextButton(onClick = onClick, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth()) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(subtitle, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun ConfirmDialog(title: String, body: String, action: String, onDismiss: () -> Unit, onConfirm: () -> Unit) = AlertDialog(
    onDismissRequest = onDismiss,
    title = { Text(title) },
    text = { Text(body) },
    confirmButton = { TextButton(onClick = { onDismiss(); onConfirm() }) { Text(action, color = MaterialTheme.colorScheme.error) } },
    dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_cancel)) } },
)
