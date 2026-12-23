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
import com.syncliko.android.sync.ConnectionProblem
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.SendResult
import com.syncliko.protocol.Endpoint
import com.syncliko.transport.SyncClient

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HomeScreen(controller: Controller, onOpenSettings: () -> Unit) {
    val history = rememberHistoryList(controller)
    val problem by controller.problem.collectAsStateWithLifecycle()
    val paused by controller.paused.collectAsStateWithLifecycle()
    val setup = rememberSetup(controller)
    val list = rememberLazyListState()
    val searching = history.query != null
    LaunchedEffect(searching) { if (searching) list.scrollToItem(0) }
    val width = rememberWidthClass()
    // Cards that have nothing to say aren't in the list at all: an empty one would still take up its spacing.
    fun LazyListScope.cards() {
        // One card, whatever it says: a second one inserted above it would appear out of sight, above the list.
        item(key = "status") {
            if (problem != ConnectionProblem.NONE && !paused) {
                ProblemCard(controller, problem, Modifier.animateItem())
            } else {
                StatusCard(controller, Modifier.animateItem())
            }
        }
        item(key = "auto") { AutoSendCard(controller, onOpenSettings, Modifier.animateItem()) }
        if (setup.needed) item(key = "setup") { SetupCard(setup, Modifier.animateItem()) }
    }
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
                if (!searching) cards()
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

@Composable
private fun ProblemCard(controller: Controller, problem: ConnectionProblem, modifier: Modifier) {
    val mac by controller.mac.collectAsStateWithLifecycle()
    val name = mac?.name ?: "Mac"
    val (title, body) = when (problem) {
        ConnectionProblem.MAC_FORGOT_PHONE -> R.string.problem_forgot_title to R.string.problem_forgot_body
        ConnectionProblem.PHONE_KEY_BROKEN -> R.string.problem_key_title to R.string.problem_key_body
        ConnectionProblem.MAC_IDENTITY_CHANGED, ConnectionProblem.NONE -> R.string.problem_identity_title to R.string.problem_identity_body
    }
    SectionCard(modifier, color = MaterialTheme.colorScheme.errorContainer) {
        Row(verticalAlignment = Alignment.Top) {
            Icon(Icons.Rounded.LinkOff, null, tint = MaterialTheme.colorScheme.onErrorContainer)
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text(
                    stringResource(title, name),
                    style = MaterialTheme.typography.titleMedium,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
                Text(
                    stringResource(body),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            }
        }
        Button(
            onClick = controller::unpair,
            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error, contentColor = MaterialTheme.colorScheme.onError),
            modifier = Modifier.align(Alignment.End),
        ) { Text(stringResource(R.string.action_pair_again)) }
    }
}

@Composable
private fun StatusCard(controller: Controller, modifier: Modifier) {
    val mac by controller.mac.collectAsStateWithLifecycle()
    val state by controller.connection.collectAsStateWithLifecycle()
    val paused by controller.paused.collectAsStateWithLifecycle()
    val problem by controller.problem.collectAsStateWithLifecycle()
    val feedback = LocalFeedback.current
    val extras = Syncliko.colors
    val macName = mac?.name ?: "Mac"
    val status = syncStatus(state, paused, problem)
    val connected = status == SyncStatus.CONNECTED

    val title = when (status) {
        SyncStatus.PAUSED -> stringResource(R.string.status_paused)
        SyncStatus.PAUSED_ON_MAC -> stringResource(R.string.status_paused_on_mac, macName)
        SyncStatus.CONNECTED -> stringResource(R.string.status_connected)
        SyncStatus.OFFLINE, SyncStatus.NEEDS_PAIRING -> stringResource(R.string.status_offline, macName)
        SyncStatus.CONNECTING -> stringResource(R.string.status_connecting)
    }
    val subtitle = when (status) {
        SyncStatus.PAUSED -> stringResource(R.string.status_paused_body)
        SyncStatus.PAUSED_ON_MAC -> stringResource(R.string.status_paused_on_mac_body)
        SyncStatus.CONNECTED -> {
            val c = state as SyncClient.State.Connected
            stringResource(if (c.endpoint.kind == Endpoint.Kind.TAILSCALE) R.string.status_via_tailscale else R.string.status_via_wifi, c.peer.deviceName)
        }
        SyncStatus.OFFLINE -> stringResource(R.string.status_offline_hint)
        SyncStatus.NEEDS_PAIRING -> stringResource(R.string.status_pair_again_hint)
        SyncStatus.CONNECTING -> stringResource(R.string.status_looking_for, macName)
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
                                SyncStatus.PAUSED, SyncStatus.PAUSED_ON_MAC -> MaterialTheme.colorScheme.outline
                                else -> extras.warning
                            },
                            pulsing = status == SyncStatus.CONNECTING || status == SyncStatus.OFFLINE,
                        )
                        Spacer(Modifier.width(10.dp))
                        Text(title, color = onColor, style = MaterialTheme.typography.titleLarge, fontWeight = FontWeight.SemiBold)
                    }
                    Spacer(Modifier.height(6.dp))
                    Text(subtitle, color = onColorVariant, style = MaterialTheme.typography.bodyLarge)
                }
                when (status) {
                    SyncStatus.PAUSED -> StatusButton(R.string.action_resume, Icons.Rounded.PlayArrow) { controller.setPaused(false) }
                    SyncStatus.OFFLINE -> {
                        // The same button while an attempt runs, so a second tap can't hit something else.
                        val trying = state is SyncClient.State.Connecting
                        StatusButton(R.string.conn_reconnect, Icons.Rounded.RestartAlt, busy = trying) { if (!trying) controller.reconnectNow() }
                    }
                    SyncStatus.CONNECTED, SyncStatus.CONNECTING -> StatusButton(
                        R.string.action_send_clipboard,
                        Icons.Rounded.ContentPaste,
                        colors = if (connected) {
                            ButtonDefaults.filledTonalButtonColors(containerColor = extras.onHero.copy(alpha = 0.18f), contentColor = extras.onHero)
                        } else {
                            ButtonDefaults.filledTonalButtonColors()
                        },
                    ) { controller.sendCurrentClipboard(force = true) { feedback.show(it) } }
                    SyncStatus.PAUSED_ON_MAC, SyncStatus.NEEDS_PAIRING -> Unit
                }
            }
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
    Spacer(Modifier.height(20.dp))
    FilledTonalButton(onClick = onClick, colors = colors) {
        if (busy) CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp) else Icon(icon, null, Modifier.size(18.dp))
        Spacer(Modifier.width(8.dp))
        Text(stringResource(text))
    }
}

fun sendResultText(context: Context, result: SendResult, macName: String): String = when (result) {
    SendResult.SENT -> context.getString(R.string.send_sent, macName)
    SendResult.QUEUED -> context.getString(R.string.send_queued, macName)
    SendResult.NOTHING -> context.getString(R.string.send_nothing)
    SendResult.DUPLICATE -> context.getString(R.string.send_duplicate, macName)
    SendResult.PAUSED -> context.getString(R.string.send_paused)
    SendResult.TOO_LARGE -> context.getString(R.string.send_too_large)
    SendResult.UNSUPPORTED -> context.getString(R.string.send_unsupported)
    SendResult.NOT_PAIRED -> context.getString(R.string.send_not_paired)
    SendResult.PAUSED_ON_MAC -> context.getString(R.string.send_paused_on_mac, macName)
}

/** For the invisible activities (share, selection menu, tile), which have no UI to host a snackbar. */
fun toast(context: Context, result: SendResult, macName: String) {
    Toast.makeText(context, sendResultText(context, result, macName), Toast.LENGTH_SHORT).show()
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
) {
    val needed get() = localNetwork != null || notifications != null || restricted || battery || autostart != null
}

@Composable
private fun rememberSetup(controller: Controller): Setup {
    val context = LocalContext.current
    val activity = LocalActivity.current
    val state by controller.connection.collectAsStateWithLifecycle()
    val hosted by controller.hostedByAccessibility.collectAsStateWithLifecycle()
    var notificationsGranted by remember { mutableStateOf(true) }
    var notificationsDeclined by remember { mutableStateOf(controller.store.notificationsDeclined) }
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

    return Setup(
        // Connected over the LAN already works; don't nag.
        localNetwork = {
            askedAt = SystemClock.elapsedRealtime()
            requestLocalNetwork.launch(LocalNetwork.PERMISSION)
        }.takeIf { !localNetwork && state !is SyncClient.State.Connected },
        notifications = {
            askedAt = SystemClock.elapsedRealtime()
            if (Build.VERSION.SDK_INT >= 33) requestNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        }.takeIf { !notificationsGranted && !notificationsDeclined },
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
        context.getString(R.string.send_to_mac),
        AndroidIcon.createWithResource(context, R.drawable.ic_tile),
        ContextCompat.getMainExecutor(context),
    ) { }
}
