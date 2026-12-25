package com.syncliko.android.ui

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.retain.retain
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.syncliko.android.R
import com.syncliko.android.files.FileIntake
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.DeviceState
import com.syncliko.android.sync.DeviceStatus
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.withTimeoutOrNull

/**
 * What the "Send files" button does: Android's file picker, and then [SendFiles]. Belongs above the screens: going from one to
 * another must not drop files that are being opened.
 */
@Composable
fun rememberFilePicker(controller: Controller): () -> Unit {
    val context = LocalContext.current
    val messenger = LocalMessenger.current
    // Not in the saved state: that's written when the user leaves the app, and would bring back files that were sent after that.
    var picked by retain { mutableStateOf(emptyList<Uri>()) }
    val pick = rememberLauncherForActivityResult(PickFiles) { if (it.isNotEmpty()) picked = it }
    val askForNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { pick.launch(ANY_TYPE) }
    if (picked.isNotEmpty()) {
        SendFiles(controller, picked) { message ->
            picked = emptyList()
            if (message != null) messenger.show(message)
        }
    }
    return pick@{
        // The last ones are still being opened, which isn't always visible.
        if (picked.isNotEmpty()) return@pick
        // A good moment to ask, once: files take a while, and notifications tell when one didn't make it.
        val isOff = Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        if (isOff && !controller.store.askedForFileNotifications) {
            controller.store.askedForFileNotifications = true
            askForNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            pick.launch(ANY_TYPE)
        }
    }
}

private val ANY_TYPE = arrayOf("*/*")

private object PickFiles : ActivityResultContracts.OpenMultipleDocuments() {
    /** Without this category there'd be documents that exist only online and have no file to send. */
    override fun createIntent(context: Context, input: Array<String>) = super.createIntent(context, input).addCategory(Intent.CATEGORY_OPENABLE)
}

private enum class Stage { LOOKING, OPENING, OPEN, HANDLED }

/**
 * Takes files from another app into the queue of a device, and asks for the device if there are several. The screen that shows this has
 * to stay until [onDone], because the right to read the files goes with it. Nothing is visible while there's nothing to ask and
 * it's quick.
 *
 * @param sendAsClip a chance to do something better with them. Returns true if it did; then [onDone] isn't called.
 * @param onDone gets what to tell the user, or null if they changed their mind.
 */
@Composable
fun SendFiles(controller: Controller, uris: List<Uri>, sendAsClip: suspend () -> Boolean = { false }, onDone: (message: String?) -> Unit) {
    val context = LocalContext.current
    val done by rememberUpdatedState(onDone)
    val devices by controller.devices.collectAsStateWithLifecycle()
    // Two phones never connect to each other, and files aren't left with a third device.
    val targets = remember(devices) { devices.filter { it.enabled && !it.isPhone }.sortedByDescending { it.id == controller.store.lastFileMac } }
    // Not in the saved state either: the next files would go there without a question.
    var chosen by retain { mutableStateOf<String?>(null) }
    var stage by remember { mutableStateOf(Stage.LOOKING) }
    val intake = remember { FileIntake(context.applicationContext, uris) }
    DisposableEffect(intake) { onDispose(intake::close) }
    var isCancelled by remember { mutableStateOf(false) }
    // The screen may take a moment to go, and nothing must slip out meanwhile.
    fun cancel() {
        isCancelled = true
        done(null)
    }

    LaunchedEffect(intake) {
        if (sendAsClip()) {
            stage = Stage.HANDLED
            return@LaunchedEffect
        }
        val refusal = refusal(context, devices, targets)
        if (refusal != null) return@LaunchedEffect done(refusal)
        if (targets.size == 1) chosen = targets.single().id
        stage = Stage.OPENING
        intake.open()
        // Not one of them: then it doesn't matter for which device.
        if (intake.failures == uris.size) return@LaunchedEffect done(openingFailure(context, intake))
        stage = Stage.OPEN
        // Not in an effect of its own: that would start only with the next frame, and there is none if the user has left meanwhile.
        val id = snapshotFlow { chosen }.filterNotNull().first()
        // Often the connection is just coming up (the screen was off a second ago). Don't call a device offline before it had a chance.
        withTimeoutOrNull(CONNECT_PATIENCE_MS) { controller.devices.first { controller.device(id)?.status != DeviceStatus.CONNECTING } }
        if (!isCancelled) done(queue(context, controller, id, intake))
    }

    val isSlow by produceState(false) {
        delay(PATIENCE_MS)
        value = true
    }
    when {
        isCancelled || stage == Stage.HANDLED -> Unit
        stage != Stage.LOOKING && chosen == null -> DeviceDialog(targets, onChoose = { chosen = it.id }, onCancel = ::cancel)
        stage != Stage.OPEN && isSlow -> PreparingDialog(uris.size, onCancel = ::cancel)
    }
}

private const val PATIENCE_MS = 1_000L
private const val CONNECT_PATIENCE_MS = 2_000L

/** Why files can't be sent at all, or null if they can. With several devices the user finds out while choosing. */
private fun refusal(context: Context, devices: List<DeviceState>, targets: List<DeviceState>): String? {
    val only = targets.singleOrNull()
    return when {
        devices.isEmpty() -> context.getString(R.string.send_not_paired)
        targets.isEmpty() && devices.any { it.enabled } -> context.getString(R.string.files_no_computer)
        targets.isEmpty() -> context.getString(R.string.send_all_off)
        only?.takesNoFiles == true -> context.getString(R.string.files_update, only.label)
        only?.status == DeviceStatus.NEEDS_PAIRING -> context.getString(R.string.files_pair_first, only.label)
        else -> null
    }
}

/** Hands the open files over for the device [id], and returns what to tell the user. */
private fun queue(context: Context, controller: Controller, id: String, intake: FileIntake): String {
    val device = controller.device(id) ?: return context.getString(R.string.send_not_paired)
    if (device.takesNoFiles) return context.getString(R.string.files_update, device.label)
    val files = intake.take()
    controller.sendFiles(id, files)
    val result = when {
        controller.paused.value -> context.getString(R.string.files_paused_here, device.label)
        device.holdsFiles -> context.getString(R.string.files_paused_there, device.label)
        device.isConnected -> context.getString(R.string.files_sending, device.label)
        else -> context.resources.getQuantityString(R.plurals.files_waiting, files.size, device.label)
    }
    return listOfNotNull(result, openingFailure(context, intake)).joinToString(". ")
}

/** Null if all files could be opened. */
private fun openingFailure(context: Context, intake: FileIntake): String? = when {
    intake.noSpace -> context.getString(R.string.files_no_space_here)
    intake.failures > 0 -> context.resources.getQuantityString(R.plurals.files_unreadable, intake.failures, intake.failures)
    else -> null
}

@Composable
private fun DeviceDialog(devices: List<DeviceState>, onChoose: (DeviceState) -> Unit, onCancel: () -> Unit) = AlertDialog(
    onDismissRequest = onCancel,
    title = { Text(stringResource(R.string.files_which_device)) },
    text = {
        Column(Modifier.verticalScroll(rememberScrollState())) {
            for (device in devices) {
                val isAble = !device.takesNoFiles && device.status != DeviceStatus.NEEDS_PAIRING
                Row(
                    Modifier
                        .fillMaxWidth()
                        .clip(MaterialTheme.shapes.small)
                        .clickable(enabled = isAble) { onChoose(device) }
                        .heightIn(min = 56.dp)
                        .padding(horizontal = 8.dp, vertical = 8.dp)
                        .alpha(if (isAble) 1f else 0.5f),
                    horizontalArrangement = Arrangement.spacedBy(14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    StatusDot(if (device.status == DeviceStatus.CONNECTED) Syncliko.colors.online else MaterialTheme.colorScheme.outlineVariant, pulsing = false)
                    Column {
                        Text(device.label, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurface, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        Text(if (device.takesNoFiles) stringResource(R.string.files_update_there) else shortStatus(device), style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
        }
    },
    confirmButton = { TextButton(onClick = onCancel) { Text(stringResource(R.string.action_cancel)) } },
)

/** For an app that takes its time, maybe because it downloads the files first. */
@Composable
private fun PreparingDialog(files: Int, onCancel: () -> Unit) = AlertDialog(
    onDismissRequest = onCancel,
    text = {
        Row(horizontalArrangement = Arrangement.spacedBy(20.dp), verticalAlignment = Alignment.CenterVertically) {
            CircularProgressIndicator(Modifier.size(28.dp), strokeWidth = 3.dp)
            Text(pluralStringResource(R.plurals.files_preparing, files, files), style = MaterialTheme.typography.bodyLarge)
        }
    },
    confirmButton = { TextButton(onClick = onCancel) { Text(stringResource(R.string.action_cancel)) } },
)
