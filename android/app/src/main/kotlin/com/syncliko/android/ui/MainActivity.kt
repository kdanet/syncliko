package com.syncliko.android.ui

import android.content.Intent
import android.os.Bundle
import android.view.HapticFeedbackConstants
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarResult
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.withStarted
import com.syncliko.android.R
import com.syncliko.android.SynclikoApp
import com.syncliko.android.core.LocalNetwork
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.PairingState
import com.syncliko.android.sync.PendingInvite
import com.syncliko.android.sync.SendReport
import com.syncliko.android.sync.SendResult
import com.syncliko.android.sync.Watchdog
import com.syncliko.protocol.toHex
import kotlinx.coroutines.launch

/** In-app feedback: a snackbar plus haptics (system toasts are for the invisible activities only). */
fun interface Feedback {
    fun show(report: SendReport)
}

/** Snackbars; [onAction] runs if the user taps the button. */
fun interface Messenger {
    fun show(text: String, action: String?, onAction: () -> Unit)
    fun show(text: String) = show(text, null) {}
}

val LocalFeedback = staticCompositionLocalOf<Feedback> { Feedback { } }
val LocalMessenger = staticCompositionLocalOf<Messenger> { Messenger { _, _, _ -> } }

class MainActivity : ComponentActivity() {
    private val controller get() = (application as SynclikoApp).controller

    private enum class Screen { HOME, SETTINGS }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // A recreated activity (rotation, theme change) must not re-run a pairing link.
        if (savedInstanceState == null) handleDeepLink(intent)
        setContent {
            val dynamicColor by controller.dynamicColor.collectAsStateWithLifecycle()
            SynclikoTheme(dynamicColor = dynamicColor) {
                Root(controller)
            }
        }
    }

    @Composable
    private fun Root(controller: Controller) {
        val devices by controller.devices.collectAsStateWithLifecycle()
        val pairing by controller.pairing.collectAsStateWithLifecycle()
        val adding by controller.adding.collectAsStateWithLifecycle()
        var screen by rememberSaveable { mutableStateOf(Screen.HOME) }
        // Pairing takes the whole screen, also for one more device: its code has to be compared.
        val target = if (devices.isEmpty() || adding != null || pairing != PairingState.Idle) null else screen
        BackHandler(enabled = target == Screen.SETTINGS) { screen = Screen.HOME }
        // Removing happens in Settings; a new device starts at home.
        LaunchedEffect(devices.isEmpty()) { if (devices.isEmpty()) screen = Screen.HOME }

        val snackbar = remember { SnackbarHostState() }
        val scope = rememberCoroutineScope()
        val context = LocalContext.current
        val view = LocalView.current
        val lifecycle = LocalLifecycleOwner.current.lifecycle
        val messenger = remember(scope, snackbar, lifecycle) {
            Messenger { text, action, onAction ->
                snackbar.currentSnackbarData?.dismiss()
                scope.launch {
                    // Files are still opened after the user has left, and a message would be over before they are back.
                    lifecycle.withStarted {}
                    val duration = if (action == null) SnackbarDuration.Short else SnackbarDuration.Long
                    if (snackbar.showSnackbar(text, action, duration = duration) == SnackbarResult.ActionPerformed) onAction()
                }
            }
        }
        LaunchedEffect(controller, messenger) { controller.notices.collect { messenger.show(it) } }
        val feedback = Feedback { report ->
            if (report.result == SendResult.SENT) view.performHapticFeedback(HapticFeedbackConstants.CONFIRM)
            messenger.show(sendResultText(context, report))
        }

        CompositionLocalProvider(LocalFeedback provides feedback, LocalMessenger provides messenger) {
            val sendFiles = rememberFilePicker(controller)
            // Edge to edge, the keyboard doesn't resize the window: keep the search results and snackbars above it.
            Box(Modifier.fillMaxSize().imePadding()) {
                AnimatedContent(
                    targetState = target,
                    transitionSpec = {
                        when {
                            initialState == Screen.HOME && targetState == Screen.SETTINGS ->
                                (slideInHorizontally { it / 4 } + fadeIn()) togetherWith (slideOutHorizontally { -it / 8 } + fadeOut())
                            initialState == Screen.SETTINGS && targetState == Screen.HOME ->
                                (slideInHorizontally { -it / 8 } + fadeIn()) togetherWith (slideOutHorizontally { it / 4 } + fadeOut())
                            else -> (fadeIn() + scaleIn(initialScale = 0.97f)) togetherWith fadeOut()
                        }
                    },
                    label = "root",
                ) { shown ->
                    when (shown) {
                        null -> OnboardingScreen(controller)
                        Screen.HOME -> HomeScreen(controller, sendFiles, onOpenSettings = { screen = Screen.SETTINGS })
                        Screen.SETTINGS -> SettingsScreen(controller, onBack = { screen = Screen.HOME })
                    }
                }
                SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(16.dp))
            }
            InviteDialog(controller)
        }
    }

    /** Pairing links from outside the app are confirmed explicitly; they can't silently re-pair the phone. */
    @Composable
    private fun InviteDialog(controller: Controller) {
        val invite by controller.pendingInvite.collectAsStateWithLifecycle()
        val devices by controller.devices.collectAsStateWithLifecycle()
        val context = LocalContext.current
        // Android 17 blocks the local network without this permission. Ask first; Tailscale works without it.
        val localNetworkRequest = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { controller.confirmInvite() }
        val pending = invite ?: return
        val old = (pending as? PendingInvite.Old)?.invite
        val known = if (old != null) devices.firstOrNull { it.id == old.deviceId }?.label else (pending as? PendingInvite.New)?.known
        val replaced = old?.let(controller::replacedBy)
        AlertDialog(
            onDismissRequest = controller::dismissInvite,
            title = {
                // The new links don't say whose they are. The codes are compared in the next step.
                val name = known ?: old?.deviceName
                Text(if (name == null) stringResource(R.string.invite_title_new) else stringResource(if (known != null) R.string.invite_title_again else R.string.invite_title, name))
            },
            text = {
                Column(Modifier.verticalScroll(rememberScrollState())) {
                    Text(stringResource(R.string.invite_body))
                    if (old == null) return@Column
                    Text(
                        stringResource(R.string.invite_fingerprint, old.fingerprint.toHex().take(16).chunked(4).joinToString(" ")),
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.padding(top = 12.dp),
                    )
                    if (replaced != null) {
                        Text(
                            stringResource(R.string.invite_replace, replaced.label),
                            color = MaterialTheme.colorScheme.error,
                            modifier = Modifier.padding(top = 8.dp),
                        )
                    } else if (known == null && devices.isNotEmpty()) {
                        Text(stringResource(R.string.invite_also, old.deviceName), modifier = Modifier.padding(top = 8.dp))
                    }
                }
            },
            confirmButton = {
                TextButton(onClick = {
                    if (LocalNetwork.isGranted(context)) controller.confirmInvite() else localNetworkRequest.launch(LocalNetwork.PERMISSION)
                }) { Text(stringResource(R.string.action_pair)) }
            },
            dismissButton = { TextButton(onClick = controller::dismissInvite) { Text(stringResource(R.string.action_cancel)) } },
        )
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handleDeepLink(intent)
    }

    override fun onResume() {
        super.onResume()
        sendWhenFocused = true
        controller.ensureRunning()
        controller.reconnectNow()
        controller.onUserPresent()
        controller.capture.onAppForeground()
        if (controller.active.isNotEmpty()) Watchdog.schedule(this)
    }

    /** Set when the app is opened; closing a menu or a dialog gives focus too, and isn't opening. */
    private var sendWhenFocused = false

    /** Opening the app counts as "I want this on my other devices": send the clipboard if it's new. */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || !sendWhenFocused) return
        sendWhenFocused = false
        if (controller.active.isNotEmpty() && controller.store.sendOnOpen && !controller.paused.value) {
            controller.sendCurrentClipboard(force = false)
        }
    }

    private fun handleDeepLink(intent: Intent?) {
        val data = intent?.data ?: return
        // Opened from Recents, Android repeats the link that once started the app. Its code is long used.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        if (data.scheme == "syncliko" && data.host == "pair") {
            controller.offerInvite(data.toString())
            setIntent(Intent(this, MainActivity::class.java))
        }
    }
}
