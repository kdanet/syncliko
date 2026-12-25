package com.syncliko.android.ui

import android.Manifest
import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon as AndroidIcon
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.widget.Toast
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AttachFile
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.BatteryChargingFull
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.LinkOff
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.RestartAlt
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.TextFields
import androidx.compose.material.icons.rounded.ViewModule
import androidx.compose.material.icons.rounded.Wifi
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.syncliko.android.R
import com.syncliko.android.capture.CaptureEngine
import com.syncliko.android.capture.ClipboardTileService
import com.syncliko.android.core.LocalNetwork
import com.syncliko.android.core.OemGuidance
import com.syncliko.android.sync.Asking
import com.syncliko.android.sync.ConnectionProblem
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.Fate
import com.syncliko.android.sync.DeviceState
import com.syncliko.android.sync.DeviceStatus
import com.syncliko.android.sync.SendReport
import com.syncliko.android.sync.SendResult
import com.syncliko.android.sync.SyncStatus
import com.syncliko.android.sync.deviceNames
import com.syncliko.android.sync.overallStatus

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HomeScreen(controller: Controller, onSendFiles: () -> Unit, onOpenSettings: () -> Unit) {
    val history = rememberHistoryList(controller)
    val devices by controller.devices.collectAsStateWithLifecycle()
    val asking by controller.asking.collectAsStateWithLifecycle()
    val paused by controller.paused.collectAsStateWithLifecycle()
    val phoneKeyBroken by controller.phoneKeyBroken.collectAsStateWithLifecycle()
    val status = overallStatus(devices, paused, phoneKeyBroken)
    val files by controller.files.log.collectAsStateWithLifecycle()
    val hasReceived = files.over.any { it.location != null }
    val setup = rememberSetup(controller)
    val list = rememberLazyListState()
    val searching = history.query != null
    LaunchedEffect(searching) { if (searching) list.scrollToItem(0) }
    val width = rememberWidthClass()
    // Cards that have nothing to say aren't in the list at all: an empty one would still take up its spacing.
    fun LazyListScope.cards() {
        // One card, whatever it says: a second one inserted above it would appear out of sight, above the list.
        item(key = "status") {
            if (status == SyncStatus.NEEDS_PAIRING || status == SyncStatus.PHONE_KEY_BROKEN) {
                ProblemCard(controller, devices, status == SyncStatus.PHONE_KEY_BROKEN, Modifier.animateItem())
            } else {
                StatusCard(controller, devices, status, onSendFiles, Modifier.animateItem())
            }
        }
        for (question in asking) item(key = "asking ${question.id}") { AskingCard(controller, question, Modifier.animateItem()) }
        item(key = "auto") { AutoSendCard(controller, onOpenSettings, Modifier.animateItem()) }
        if (setup.needed) item(key = "setup") { SetupCard(setup, Modifier.animateItem()) }
    }
    fun LazyListScope.files() = fileItems(files, controller, devices, paused, history.now, setup.fileNotifications.takeIf { hasReceived }, setup.declineFileNotifications)
    val scroll = TopAppBarDefaults.pinnedScrollBehavior()
    val topBar = @Composable {
        TopAppBar(
            title = { Text(stringResource(R.string.app_name), fontWeight = FontWeight.SemiBold, style = MaterialTheme.typography.titleLarge) },
            actions = { SettingsButton(onOpenSettings) },
            // The bar has 16 dp of its own; line up with the cards on wide screens.
            modifier = Modifier.padding(horizontal = width.gutter - 16.dp),
            scrollBehavior = scroll,
            colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surface, scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer),
        )
    }

    if (width == WidthClass.COMPACT) {
        // Phone / cover screen: status first, then history, then the rarely-needed cards.
        Scaffold(modifier = Modifier.nestedScroll(scroll.nestedScrollConnection), containerColor = MaterialTheme.colorScheme.surface, topBar = topBar) { padding ->
            LazyColumn(
                state = list,
                contentPadding = PaddingValues(start = width.gutter, end = width.gutter, top = padding.calculateTopPadding() + 4.dp, bottom = padding.calculateBottomPadding() + 88.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                // While searching, only the results: above the keyboard there's no room for anything else.
                if (!searching) {
                    cards()
                    files()
                }
                historyItems(history)
                if (!searching) item(key = "manual") { ManualSendCard() }
            }
        }
    } else {
        // Unfolded / tablet: status and controls on the left, history on the right.
        Scaffold(containerColor = MaterialTheme.colorScheme.surface, topBar = topBar) { padding ->
            Row(
                Modifier.fillMaxSize().padding(top = padding.calculateTopPadding()).padding(horizontal = width.gutter),
                horizontalArrangement = Arrangement.spacedBy(24.dp),
            ) {
                LazyColumn(
                    contentPadding = PaddingValues(top = 4.dp, bottom = 24.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier.weight(1f).widthIn(max = 520.dp).windowInsetsPadding(WindowInsets.navigationBars),
                ) {
                    cards()
                    item(key = "manual") { ManualSendCard() }
                }
                LazyColumn(
                    contentPadding = PaddingValues(top = 4.dp, bottom = 24.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.weight(if (width == WidthClass.EXPANDED) 1.15f else 1f).fillMaxSize().windowInsetsPadding(WindowInsets.navigationBars),
                ) {
                    if (!searching) files()
                    historyItems(history)
                }
            }
        }
    }
}

@Composable
private fun SettingsButton(onClick: () -> Unit) {
    IconButton(onClick = onClick) { Icon(Icons.Rounded.Settings, stringResource(R.string.action_settings)) }
}

/** Nothing is connected, and it's something the user can fix. */
@Composable
private fun ProblemCard(controller: Controller, devices: List<DeviceState>, phoneKeyBroken: Boolean, modifier: Modifier) {
    val several = devices.size > 1
    // No device in particular is to blame for the key, so with several it's up to the user which one comes first.
    val device = if (phoneKeyBroken) devices.singleOrNull() else devices.firstOrNull { it.status == DeviceStatus.NEEDS_PAIRING }
    val (title, body) = when {
        phoneKeyBroken -> R.string.problem_key_title to (if (several) R.string.problem_key_body_many else R.string.problem_key_body)
        device?.problem == ConnectionProblem.FORGOT_PHONE -> R.string.problem_forgot_title to R.string.problem_forgot_body
        device?.problem == ConnectionProblem.PHONE_KEY_REPLACED -> R.string.pair_again_title to R.string.problem_newkey_body
        else -> R.string.problem_identity_title to R.string.problem_identity_body
    }
    val onColor = MaterialTheme.colorScheme.onErrorContainer
    SectionCard(modifier, color = MaterialTheme.colorScheme.errorContainer) {
        Row(verticalAlignment = Alignment.Top) {
            Icon(Icons.Rounded.LinkOff, null, tint = onColor)
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(stringResource(title, device?.label.orEmpty()), style = MaterialTheme.typography.titleMedium, color = onColor)
                Text(stringResource(body), style = MaterialTheme.typography.bodyMedium, color = onColor)
            }
        }
        Button(
            onClick = { controller.startAdding(replacing = device) },
            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error, contentColor = MaterialTheme.colorScheme.onError),
            modifier = Modifier.align(Alignment.End),
        ) { Text(stringResource(R.string.action_pair_again)) }
        if (several && !phoneKeyBroken) DeviceList(controller, devices.filter { it != device }, onColor, online = onColor)
    }
}

@Composable
private fun StatusCard(controller: Controller, devices: List<DeviceState>, status: SyncStatus, onSendFiles: () -> Unit, modifier: Modifier) {
    val feedback = LocalFeedback.current
    val context = LocalContext.current
    val extras = Syncliko.colors
    val several = devices.size > 1
    val connected = status == SyncStatus.CONNECTED
    val name = deviceNames(context, devices.filter { it.enabled }.ifEmpty { devices }.map { it.label })

    val title = when (status) {
        SyncStatus.PAUSED -> stringResource(R.string.status_paused)
        SyncStatus.PAUSED_THERE ->
            stringResource(R.string.status_paused_there, deviceNames(context, devices.filter { it.status == DeviceStatus.PAUSED_THERE }.map { it.label }))
        SyncStatus.CONNECTED -> stringResource(R.string.status_connected)
        SyncStatus.CONNECTING -> stringResource(R.string.status_connecting)
        SyncStatus.ALL_OFF -> if (several) stringResource(R.string.status_all_off) else stringResource(R.string.status_off, name)
        else -> if (several) stringResource(R.string.status_none_nearby) else stringResource(R.string.status_offline, name)
    }
    val subtitle = when (status) {
        SyncStatus.PAUSED, SyncStatus.ALL_OFF -> stringResource(R.string.status_paused_body)
        SyncStatus.PAUSED_THERE -> stringResource(R.string.status_paused_there_body)
        // With several the list below tells.
        SyncStatus.CONNECTED -> devices.singleOrNull()?.let { stringResource(if (it.isRemote) R.string.status_via_tailscale else R.string.status_via_wifi, name) }
        SyncStatus.CONNECTING -> stringResource(R.string.status_looking_for, name)
        else -> stringResource(if (several) R.string.status_offline_hint_many else R.string.status_offline_hint)
    }

    Surface(shape = MaterialTheme.shapes.extraLarge, color = Color.Transparent, modifier = modifier.fillMaxWidth()) {
        Box(
            Modifier
                .then(if (connected) Modifier.background(extras.heroGradient) else Modifier.background(MaterialTheme.colorScheme.surfaceContainerHigh))
                .padding(24.dp)
                .animateContentSize(),
        ) {
            val onColor = if (connected) extras.onHero else MaterialTheme.colorScheme.onSurface
            val onColorVariant = if (connected) extras.onHero.copy(alpha = 0.85f) else MaterialTheme.colorScheme.onSurfaceVariant
            Column {
                // TalkBack announces a change of state by itself.
                Column(Modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Polite }) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        StatusDot(
                            color = when (status) {
                                SyncStatus.CONNECTED -> extras.onHero
                                SyncStatus.PAUSED, SyncStatus.PAUSED_THERE, SyncStatus.ALL_OFF -> MaterialTheme.colorScheme.outline
                                else -> extras.warning
                            },
                            pulsing = status == SyncStatus.CONNECTING || status == SyncStatus.OFFLINE,
                        )
                        Spacer(Modifier.width(10.dp))
                        Text(title, color = onColor, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                    }
                    if (subtitle != null) {
                        Spacer(Modifier.height(6.dp))
                        Text(subtitle, color = onColorVariant, style = MaterialTheme.typography.bodyLarge)
                    }
                }
                if ((several && status != SyncStatus.PAUSED) || status == SyncStatus.ALL_OFF) {
                    Spacer(Modifier.height(12.dp))
                    val online = if (connected) extras.onHero else extras.online
                    DeviceList(controller, devices, onColor, online, switches = status == SyncStatus.ALL_OFF)
                    // Why so many need pairing at once. Said here, not for each of them.
                    if (devices.any { it.status == DeviceStatus.NEEDS_PAIRING && it.problem == ConnectionProblem.PHONE_KEY_REPLACED }) {
                        Text(stringResource(R.string.problem_newkey_body), color = onColorVariant, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                if (status != SyncStatus.PAUSED_THERE && status != SyncStatus.ALL_OFF) {
                    // The two buttons don't always fit next to each other.
                    FlowRow(Modifier.padding(top = 20.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        when (status) {
                            SyncStatus.PAUSED -> StatusButton(R.string.action_resume, Icons.Rounded.PlayArrow) { controller.setPaused(false) }
                            SyncStatus.OFFLINE -> {
                                // The same button while an attempt runs, so a second tap can't hit something else.
                                val trying = devices.any { it.isTrying }
                                StatusButton(R.string.conn_reconnect, Icons.Rounded.RestartAlt, busy = trying) { if (!trying) controller.reconnectNow() }
                            }
                            else -> {
                                val colors = if (connected) {
                                    ButtonDefaults.filledTonalButtonColors(containerColor = extras.onHero.copy(alpha = 0.18f), contentColor = extras.onHero)
                                } else {
                                    ButtonDefaults.filledTonalButtonColors()
                                }
                                StatusButton(R.string.action_send_clipboard, Icons.Rounded.ContentPaste, colors = colors) {
                                    controller.sendCurrentClipboard(force = true) { feedback.show(it) }
                                }
                                StatusButton(R.string.action_send_files, Icons.Rounded.AttachFile, colors = colors, onClick = onSendFiles)
                            }
                        }
                    }
                }
            }
        }
    }
}

/** A server asks for the clipboard. The notification says the same, if notifications are allowed. */
@Composable
private fun AskingCard(controller: Controller, asking: Asking, modifier: Modifier) {
    SectionCard(modifier, color = MaterialTheme.colorScheme.tertiaryContainer) {
        val onColor = MaterialTheme.colorScheme.onTertiaryContainer
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(stringResource(R.string.asks_title, asking.name), style = MaterialTheme.typography.titleMedium, color = onColor)
            Text(stringResource(if (asking.isSecret) R.string.asks_secret else R.string.asks_body), style = MaterialTheme.typography.bodyMedium, color = onColor)
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = { controller.give(asking.id, yes = true) }) { Text(stringResource(R.string.asks_once)) }
            TextButton(onClick = { controller.give(asking.id, yes = true, forTenMinutes = true) }) { Text(stringResource(R.string.asks_ten_minutes), color = onColor) }
            TextButton(onClick = { controller.give(asking.id, yes = false) }) { Text(stringResource(R.string.asks_no), color = onColor) }
        }
    }
}

@Composable
private fun StatusButton(
    text: Int,
    icon: ImageVector,
    busy: Boolean = false,
    colors: ButtonColors = ButtonDefaults.filledTonalButtonColors(),
    onClick: () -> Unit,
) {
    FilledTonalButton(onClick = onClick, colors = colors) {
        if (busy) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp) else Icon(icon, null, Modifier.size(18.dp))
        Spacer(Modifier.width(8.dp))
        Text(stringResource(text))
    }
}

fun sendResultText(context: Context, report: SendReport): String {
    fun names(fate: Fate) = deviceNames(context, report.devices(fate))
    val waiting = report.devices(Fate.WAITING).size
    return when (report.result) {
        SendResult.SENT ->
            if (waiting == 0) context.getString(R.string.send_sent, names(Fate.SENT))
            else context.resources.getQuantityString(R.plurals.send_sent_some, waiting, names(Fate.SENT), names(Fate.WAITING))
        SendResult.QUEUED -> context.resources.getQuantityString(R.plurals.send_queued, waiting, names(Fate.WAITING))
        SendResult.NOTHING -> context.getString(R.string.send_nothing)
        SendResult.DUPLICATE -> context.getString(R.string.send_duplicate, names(Fate.HAS_IT))
        SendResult.PAUSED -> context.getString(R.string.send_paused)
        SendResult.TOO_LARGE -> context.getString(R.string.send_too_large)
        SendResult.UNSUPPORTED -> context.getString(R.string.send_unsupported)
        SendResult.NOT_PAIRED -> context.getString(R.string.send_not_paired)
        SendResult.PAUSED_THERE -> context.getString(R.string.send_paused_there, names(Fate.PAUSED))
        SendResult.OFFLINE -> context.getString(R.string.send_offline, names(Fate.WAITING))
        SendResult.ALL_OFF -> context.getString(R.string.send_all_off)
    }
}

/** For the invisible activities (share, selection menu, tile), which have no UI to host a snackbar. */
fun toast(context: Context, report: SendReport) {
    Toast.makeText(context, sendResultText(context, report), Toast.LENGTH_SHORT).show()
}

@Composable
private fun AutoSendCard(controller: Controller, onOpenSettings: () -> Unit, modifier: Modifier) {
    val enabled by controller.autoCapture.collectAsStateWithLifecycle()
    val status by controller.capture.status.collectAsStateWithLifecycle()
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { controller.capture.refresh() }
    val proUsable = status.method == CaptureEngine.Method.PRO && !status.proPending
    val active = enabled && (status.accessibilityOn || proUsable)
    val title = stringResource(R.string.auto_title)

    SectionCard(modifier) {
        IconRow(
            icon = Icons.Rounded.AutoAwesome,
            title = title,
            subtitle = stringResource(
                when {
                    !enabled -> R.string.auto_state_off
                    proUsable -> R.string.auto_state_pro
                    status.accessibilityOn -> R.string.auto_state_standard
                    status.proPending -> R.string.auto_state_pro_pending
                    else -> R.string.auto_state_needs_setup
                },
            ),
            iconBackground = if (active) MaterialTheme.colorScheme.primaryContainer else MaterialTheme.colorScheme.secondaryContainer,
            iconTint = if (active) MaterialTheme.colorScheme.onPrimaryContainer else MaterialTheme.colorScheme.onSecondaryContainer,
            onClick = onOpenSettings,
        ) {
            when {
                !enabled -> Switch(
                    checked = false,
                    onCheckedChange = { controller.setAutoCapture(true) },
                    modifier = Modifier.semantics { contentDescription = title },
                )
                active -> StatusDot(Syncliko.colors.online, pulsing = false)
            }
        }
        when {
            !enabled -> Text(stringResource(R.string.auto_body_off), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            !active -> {
                Text(stringResource(R.string.auto_body_setup), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Button(onClick = onOpenSettings) { Text(stringResource(R.string.action_finish_setup)) }
            }
        }
    }
}

/** What still keeps the background connection from working well, and how to fix each thing. */
private class Setup(
    val localNetwork: (() -> Unit)?,
    val notifications: (() -> Unit)?,
    val declineNotifications: () -> Unit,
    val hosted: Boolean,
    val restricted: Boolean,
    val battery: Boolean,
    val autostart: (() -> Unit)?,
    /** For the line in Files, where the card doesn't ask (any more). */
    val fileNotifications: (() -> Unit)?,
    val declineFileNotifications: () -> Unit,
) {
    val needed get() = localNetwork != null || notifications != null || restricted || battery || autostart != null
}

@Composable
private fun rememberSetup(controller: Controller): Setup {
    val context = LocalContext.current
    val activity = LocalActivity.current
    val devices by controller.devices.collectAsStateWithLifecycle()
    val hosted by controller.hostedByAccessibility.collectAsStateWithLifecycle()
    var notificationsGranted by remember { mutableStateOf(true) }
    var notificationsDeclined by remember { mutableStateOf(controller.store.notificationsDeclined) }
    var fileNotificationsDeclined by remember { mutableStateOf(controller.store.fileNotificationsDeclined) }
    var batteryUnrestricted by remember { mutableStateOf(true) }
    var backgroundRestricted by remember { mutableStateOf(false) }
    var localNetwork by remember { mutableStateOf(true) }
    var autostartDone by remember { mutableStateOf(controller.store.autostartAcknowledged) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        notificationsGranted = Build.VERSION.SDK_INT < 33 ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED
        batteryUnrestricted = context.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(context.packageName)
        backgroundRestricted = OemGuidance.isBackgroundRestricted(context)
        localNetwork = LocalNetwork.isGranted(context)
    }

    var askedAt by remember { mutableLongStateOf(0L) }

    /** After two refusals Android declines without asking, and a tap would do nothing: open the settings then. */
    fun refusedForGood(permission: String): Boolean {
        // A dialog the user saw and dismissed takes longer than this, and must not throw them into the settings.
        val askedJustNow = SystemClock.elapsedRealtime() - askedAt < 400
        return askedJustNow && activity != null && !ActivityCompat.shouldShowRequestPermissionRationale(activity, permission)
    }

    val requestNotifications = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        notificationsGranted = granted
        if (!granted && refusedForGood(Manifest.permission.POST_NOTIFICATIONS)) {
            context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
        }
    }
    val requestLocalNetwork = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        localNetwork = granted
        if (granted) controller.reconnectNow() else if (refusedForGood(LocalNetwork.PERMISSION)) context.startActivity(OemGuidance.appDetails(context))
    }

    val allowNotifications = {
        askedAt = SystemClock.elapsedRealtime()
        if (Build.VERSION.SDK_INT >= 33) requestNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
    }
    return Setup(
        // Connected over the LAN already works; don't nag.
        localNetwork = {
            askedAt = SystemClock.elapsedRealtime()
            requestLocalNetwork.launch(LocalNetwork.PERMISSION)
        }.takeIf { !localNetwork && devices.none { it.isConnected } },
        notifications = allowNotifications.takeIf { !notificationsGranted && !notificationsDeclined },
        declineNotifications = {
            controller.store.notificationsDeclined = true
            notificationsDeclined = true
        },
        hosted = hosted,
        restricted = backgroundRestricted,
        battery = !batteryUnrestricted && !backgroundRestricted,
        autostart = {
            OemGuidance.openAutostart(context)
            controller.store.autostartAcknowledged = true
            autostartDone = true
        }.takeIf { OemGuidance.hasAutostartScreen && !autostartDone },
        fileNotifications = allowNotifications.takeIf { !notificationsGranted && notificationsDeclined && !fileNotificationsDeclined },
        declineFileNotifications = {
            controller.store.fileNotificationsDeclined = true
            fileNotificationsDeclined = true
        },
    )
}

/** Things that keep the background connection alive. Shown only while something is missing. */
@Composable
private fun SetupCard(setup: Setup, modifier: Modifier) {
    val context = LocalContext.current
    SectionCard(modifier, color = MaterialTheme.colorScheme.surfaceContainerHigh) {
        Text(stringResource(R.string.setup_title), style = MaterialTheme.typography.titleMedium)
        val iconBg = MaterialTheme.colorScheme.surfaceContainerLowest
        val iconTint = Syncliko.colors.warning
        setup.localNetwork?.let { request ->
            IconRow(Icons.Rounded.Wifi, stringResource(R.string.setup_local_network), stringResource(R.string.setup_local_network_sub), iconTint, iconBg, onClick = request)
        }
        setup.notifications?.let { request ->
            val why = stringResource(if (setup.hosted) R.string.setup_notifications_sub_hosted else R.string.setup_notifications_sub)
            IconRow(Icons.Rounded.Notifications, stringResource(R.string.setup_notifications), why, iconTint, iconBg, onClick = request) {
                IconButton(onClick = setup.declineNotifications) {
                    Icon(Icons.Rounded.Close, stringResource(R.string.action_dismiss), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        if (setup.restricted) {
            IconRow(Icons.Rounded.BatteryChargingFull, stringResource(R.string.setup_restricted), stringResource(R.string.setup_restricted_sub), iconTint, iconBg,
                onClick = { context.startActivity(OemGuidance.appDetails(context)) })
        }
        if (setup.battery) {
            val samsung = OemGuidance.vendor == OemGuidance.Vendor.SAMSUNG
            IconRow(
                Icons.Rounded.BatteryChargingFull,
                stringResource(R.string.setup_battery),
                stringResource(if (samsung) R.string.setup_battery_sub_samsung else R.string.setup_battery_sub),
                iconTint,
                iconBg,
                onClick = {
                    @Suppress("BatteryLife")
                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${context.packageName}"))
                    runCatching { context.startActivity(intent) }.onFailure { context.startActivity(OemGuidance.appDetails(context)) }
                },
            )
        }
        setup.autostart?.let { open ->
            IconRow(
                Icons.Rounded.RestartAlt,
                stringResource(R.string.setup_autostart),
                stringResource(R.string.setup_autostart_sub, Build.MANUFACTURER.replaceFirstChar { it.uppercase() }),
                iconTint,
                iconBg,
                onClick = open,
            )
        }
    }
}

@Composable
private fun ManualSendCard() {
    val context = LocalContext.current
    var expanded by rememberSaveable { mutableStateOf(false) }
    val rotation by animateFloatAsState(if (expanded) 180f else 0f, label = "chevron")
    SectionCard(contentPadding = 16.dp, modifier = Modifier.animateContentSize()) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).expandable(expanded) { expanded = !expanded }.padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(stringResource(R.string.how_title), style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
            Icon(Icons.Rounded.ExpandMore, null, Modifier.rotate(rotation), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (expanded) {
            IconRow(Icons.Rounded.TextFields, stringResource(R.string.how_select), stringResource(R.string.how_select_sub))
            IconRow(Icons.Rounded.Share, stringResource(R.string.how_share), stringResource(R.string.how_share_sub))
            IconRow(Icons.Rounded.ViewModule, stringResource(R.string.how_tile), stringResource(R.string.how_tile_sub)) {
                if (Build.VERSION.SDK_INT >= 33) {
                    TextButton(onClick = { requestTile(context) }) { Text(stringResource(R.string.how_add_tile)) }
                }
            }
        }
    }
}

private fun requestTile(context: Context) {
    if (Build.VERSION.SDK_INT < 33) return
    context.getSystemService(StatusBarManager::class.java).requestAddTileService(
        ComponentName(context, ClipboardTileService::class.java),
        context.getString(R.string.send_to_devices),
        AndroidIcon.createWithResource(context, R.drawable.ic_tile),
        ContextCompat.getMainExecutor(context),
    ) { }
}
