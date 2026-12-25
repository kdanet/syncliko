package com.syncliko.android.ui

import android.content.ClipboardManager
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.requiredSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import com.syncliko.android.core.LocalNetwork
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import com.syncliko.android.R
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.PairingState
import kotlinx.coroutines.flow.filterNotNull

/** Pairing: the first device, one more, or one that has to be paired again (see [Controller.adding]). */
@Composable
fun OnboardingScreen(controller: Controller) {
    val pairing by controller.pairing.collectAsStateWithLifecycle()
    // The last one, also while the screen fades out after it's closed: its title stays the same until the end.
    var adding by remember { mutableStateOf(controller.adding.value) }
    LaunchedEffect(controller) { controller.adding.filterNotNull().collect { adding = it } }
    val phoneKeyBroken by controller.phoneKeyBroken.collectAsStateWithLifecycle()
    val orphans by controller.orphans.collectAsStateWithLifecycle()
    val context = LocalContext.current

    fun scan() {
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build()
        runCatching {
            GmsBarcodeScanning.getClient(context, options).startScan()
                .addOnSuccessListener { code -> code.rawValue?.let(controller::pair) }
                .addOnFailureListener { e ->
                    android.util.Log.w("Syncliko", "QR scanner failed", e)
                    controller.scannerFailed(e.message ?: e.javaClass.simpleName)
                }
        }.onFailure { e ->
            android.util.Log.w("Syncliko", "QR scanner unavailable", e)
            controller.scannerFailed(e.message ?: e.javaClass.simpleName)
        }
    }

    // Android 17: ask for local network access before pairing; continue either way (Tailscale works without it).
    var afterPermission by remember { mutableStateOf<(() -> Unit)?>(null) }
    val localNetworkRequest = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        afterPermission?.invoke()
        afterPermission = null
    }
    fun withLocalNetwork(action: () -> Unit) {
        if (LocalNetwork.isGranted(context)) {
            action()
        } else {
            afterPermission = action
            localNetworkRequest.launch(LocalNetwork.PERMISSION)
        }
    }

    fun pasteLink() {
        // Read now: after the permission dialog the window hasn't got its focus back yet, and Android gives nothing.
        val text = context.getSystemService(ClipboardManager::class.java).primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()
        withLocalNetwork { controller.pair(text.orEmpty()) }
    }

    BackHandler(enabled = pairing != PairingState.Idle || adding != null) {
        when (pairing) {
            PairingState.Idle -> controller.stopAdding()
            is PairingState.Failed -> controller.resetPairing()
            else -> controller.cancelPairing()
        }
    }

    val replacing = adding?.replacing
    val (title, tagline) = when {
        adding == null -> stringResource(R.string.app_name) to stringResource(R.string.onb_tagline)
        replacing != null -> stringResource(R.string.pair_again_title, replacing.label) to null
        phoneKeyBroken -> stringResource(R.string.action_pair_again) to stringResource(R.string.problem_key_body_many)
        else -> stringResource(R.string.add_device) to stringResource(R.string.add_device_body)
    }

    val owner = rememberOwnerCheck()
    val window = windowSize()
    // Side-by-side when there is room horizontally (unfolded) or little room vertically (landscape).
    val twoColumns = window.width >= 720.dp || (window.width >= 600.dp && window.height < 520.dp)

    // A Surface, not a plain background: it also sets the content color, so text without an explicit
    // color is onSurface rather than the default black.
    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
        Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.Center) {
            AnimatedContent(
                targetState = pairing,
                contentKey = { it::class },
                transitionSpec = { (fadeIn() + slideInVertically { it / 16 }) togetherWith fadeOut() },
                label = "pairing",
            ) { state ->
                Box(
                    Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(24.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    when (state) {
                        PairingState.Idle -> Welcome(title, tagline, twoColumns, onScan = { withLocalNetwork(::scan) }, onPaste = ::pasteLink) {
                            // Otherwise in Settings, but without a device there's no way to get there.
                            if (adding == null && orphans.isNotEmpty()) OrphansCard(controller, orphans, Modifier.padding(top = 24.dp))
                        }
                        PairingState.Connecting -> Progress(stringResource(R.string.pair_connecting), null, onCancel = controller::cancelPairing)
                        is PairingState.AwaitingConfirmation -> Progress(
                            stringResource(R.string.pair_confirm_title),
                            stringResource(R.string.pair_confirm_body, state.macName),
                            pulse = true,
                            code = state.code,
                            onCancel = controller::cancelPairing,
                        )
                        is PairingState.Choosing -> Choice(state, onChoose = controller::choose, onCancel = controller::cancelPairing)
                        is PairingState.Comparing -> Compare(
                            state,
                            // Letting somebody in takes more than an unlocked phone.
                            onYes = { if (state.adds) owner.then(controller::confirmCode) else controller.confirmCode() },
                            onNo = controller::cancelPairing,
                        )
                        is PairingState.Confirming -> Progress(
                            stringResource(R.string.pair_now_there, state.name),
                            stringResource(R.string.pair_now_there_body),
                            pulse = true,
                            code = state.code,
                            onCancel = controller::cancelPairing,
                        )
                        is PairingState.Failed -> Failure(state.reason, onRetry = controller::resetPairing)
                    }
                }
            }
            if (adding != null && pairing == PairingState.Idle) {
                IconButton(onClick = controller::stopAdding, modifier = Modifier.align(Alignment.TopStart).padding(4.dp)) {
                    Icon(Icons.AutoMirrored.Rounded.ArrowBack, stringResource(R.string.action_back))
                }
            }
        }
    }
}

/** The app icon itself: the S on the cobalt tile, cropped the way the launcher's adaptive-icon mask crops it
 *  (the visible part is the middle 72 of the foreground's 108 units). */
@Composable
private fun BrandTile(size: Int = 112) {
    Box(
        Modifier.size(size.dp).clip(RoundedCornerShape(percent = 28)).background(Syncliko.colors.heroGradient),
        contentAlignment = Alignment.Center,
    ) {
        Image(painterResource(R.drawable.ic_launcher_foreground), null, Modifier.requiredSize((size * 1.5f).dp))
    }
}

@Composable
private fun Hero(icon: ImageVector, pulse: Boolean = false, size: Int = 112) {
    // Only animate while waiting; a static hero must not keep the screen redrawing.
    val scale = if (pulse) {
        rememberInfiniteTransition(label = "hero").animateFloat(1f, 1.08f, infiniteRepeatable(tween(900), RepeatMode.Reverse), label = "scale").value
    } else {
        1f
    }
    Box(
        Modifier.size(size.dp).scale(scale).background(Syncliko.colors.heroGradient, CircleShape),
        contentAlignment = Alignment.Center,
    ) {
        Icon(icon, null, tint = Syncliko.colors.onHero, modifier = Modifier.size((size * 0.46f).dp))
    }
}

@Composable
private fun Welcome(title: String, tagline: String?, twoColumns: Boolean, onScan: () -> Unit, onPaste: () -> Unit, more: @Composable () -> Unit) {
    if (twoColumns) {
        Row(
            Modifier.widthIn(max = 960.dp).fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(48.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) { Intro(title, tagline) }
            Column(Modifier.weight(1f)) {
                Actions(onScan, onPaste)
                more()
            }
        }
    } else {
        Column(Modifier.widthIn(max = 440.dp).fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
            Intro(title, tagline)
            Spacer(Modifier.height(36.dp))
            Actions(onScan, onPaste)
            more()
        }
    }
}

@Composable
private fun Intro(title: String, tagline: String?) {
    BrandTile()
    Spacer(Modifier.height(28.dp))
    // A sentence with the name of a device needs more room than ours.
    val style = if (title == stringResource(R.string.app_name)) MaterialTheme.typography.displaySmall else MaterialTheme.typography.headlineMedium
    Text(title, style = style, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
    if (tagline == null) return
    Spacer(Modifier.height(10.dp))
    Text(
        tagline,
        style = MaterialTheme.typography.titleMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        textAlign = TextAlign.Center,
    )
}

@Composable
private fun Actions(onScan: () -> Unit, onPaste: () -> Unit) {
    Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.fillMaxWidth()) {
        Surface(color = MaterialTheme.colorScheme.surfaceContainerLow, shape = MaterialTheme.shapes.large, modifier = Modifier.fillMaxWidth()) {
            Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Step(1, stringResource(R.string.onb_step1))
                Step(2, stringResource(R.string.onb_step2))
                Step(3, stringResource(R.string.onb_step3))
            }
        }
        Spacer(Modifier.height(28.dp))
        Button(onClick = onScan, modifier = Modifier.fillMaxWidth().heightIn(min = 56.dp)) {
            Icon(Icons.Rounded.QrCodeScanner, null)
            Spacer(Modifier.size(10.dp))
            Text(stringResource(R.string.onb_scan), style = MaterialTheme.typography.titleMedium)
        }
        Spacer(Modifier.height(4.dp))
        TextButton(onClick = onPaste) { Text(stringResource(R.string.onb_paste)) }
    }
}

@Composable
private fun Step(n: Int, text: String) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.size(30.dp).background(MaterialTheme.colorScheme.primaryContainer, CircleShape), contentAlignment = Alignment.Center) {
            Text("$n", color = MaterialTheme.colorScheme.onPrimaryContainer, style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold)
        }
        Spacer(Modifier.width(14.dp))
        Text(text, style = MaterialTheme.typography.bodyLarge)
    }
}

@Composable
private fun Progress(title: String, subtitle: String?, pulse: Boolean = false, code: String? = null, onCancel: () -> Unit) {
    Column(Modifier.widthIn(max = 440.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Hero(Icons.Rounded.Computer, pulse = pulse)
        Spacer(Modifier.height(32.dp))
        Text(title, style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        subtitle?.let {
            Spacer(Modifier.height(8.dp))
            Text(it, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
        }
        if (code != null) {
            Spacer(Modifier.height(20.dp))
            Code(code)
        } else {
            Spacer(Modifier.height(28.dp))
            CircularProgressIndicator()
        }
        Spacer(Modifier.height(16.dp))
        TextButton(onClick = onCancel) { Text(stringResource(R.string.action_cancel)) }
    }
}

@Composable
private fun Code(code: String) {
    Surface(color = MaterialTheme.colorScheme.surfaceContainerHigh, shape = MaterialTheme.shapes.large) {
        Text(
            code,
            style = MaterialTheme.typography.displaySmall,
            fontWeight = FontWeight.SemiBold,
            letterSpacing = 4.sp,
            modifier = Modifier.padding(horizontal = 28.dp, vertical = 14.dp),
        )
    }
}

/** The person compares, not the devices: that's what keeps somebody in the middle out. So the question is about the code first. */
@Composable
private fun Compare(state: PairingState.Comparing, onYes: () -> Unit, onNo: () -> Unit) {
    Column(Modifier.widthIn(max = 440.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(stringResource(R.string.pair_same_code, state.name), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        Spacer(Modifier.height(20.dp))
        Code(state.code)
        Spacer(Modifier.height(20.dp))
        val body = when {
            state.limited && state.adds -> stringResource(R.string.pair_limited)
            state.limited -> stringResource(R.string.pair_limited_here)
            else -> pluralStringResource(R.plurals.pair_shared, state.devices, state.devices)
        }
        Text(body, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
        if (state.apart) {
            Spacer(Modifier.height(8.dp))
            Text(stringResource(R.string.pair_apart), color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
        }
        Spacer(Modifier.height(28.dp))
        Button(onClick = onYes, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.pair_yes)) }
        Spacer(Modifier.height(4.dp))
        TextButton(onClick = onNo) { Text(stringResource(R.string.pair_no)) }
    }
}

/** A computer at work mustn't get into the network at home without a question. */
@Composable
private fun Choice(state: PairingState.Choosing, onChoose: (net: String?) -> Unit, onCancel: () -> Unit) {
    var chosen by rememberSaveable { mutableStateOf<String?>(state.circles.first().net) }
    Column(Modifier.widthIn(max = 440.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Text(stringResource(if (state.limited) R.string.pair_choice_server else R.string.pair_choice, state.name), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold, textAlign = TextAlign.Center)
        Spacer(Modifier.height(20.dp))
        Column(Modifier.fillMaxWidth().selectableGroup()) {
            val names = state.circles.map { it.names.joinToString(", ") }
            state.circles.forEachIndexed { index, circle ->
                // The word "network" would say nothing to most people. With several, their devices tell which one it is.
                val title = if (names.size == 1) stringResource(R.string.pair_choice_all) else stringResource(R.string.pair_choice_with, names[index])
                Option(title, names[index].takeIf { names.size == 1 }, chosen == circle.net) { chosen = circle.net }
            }
            Option(stringResource(R.string.pair_choice_phone), stringResource(R.string.pair_choice_phone_sub), chosen == null) { chosen = null }
        }
        Spacer(Modifier.height(24.dp))
        Button(onClick = { onChoose(chosen) }, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.action_continue)) }
        Spacer(Modifier.height(4.dp))
        TextButton(onClick = onCancel) { Text(stringResource(R.string.action_cancel)) }
    }
}

@Composable
private fun Option(title: String, subtitle: String?, selected: Boolean, onClick: () -> Unit) {
    Row(
        Modifier.fillMaxWidth().clip(MaterialTheme.shapes.medium).selectable(selected, role = Role.RadioButton, onClick = onClick).heightIn(min = 56.dp).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        RadioButton(selected = selected, onClick = null)
        Spacer(Modifier.width(14.dp))
        Column {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            if (subtitle != null) Text(subtitle, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun Failure(reason: String, onRetry: () -> Unit) {
    Column(Modifier.widthIn(max = 440.dp), horizontalAlignment = Alignment.CenterHorizontally) {
        Box(Modifier.size(96.dp).background(MaterialTheme.colorScheme.errorContainer, CircleShape), contentAlignment = Alignment.Center) {
            Icon(Icons.Rounded.ErrorOutline, null, tint = MaterialTheme.colorScheme.onErrorContainer, modifier = Modifier.size(44.dp))
        }
        Spacer(Modifier.height(24.dp))
        Text(stringResource(R.string.pair_failed_title), style = MaterialTheme.typography.headlineSmall, fontWeight = FontWeight.SemiBold)
        Spacer(Modifier.height(8.dp))
        Text(reason, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center, style = MaterialTheme.typography.bodyLarge)
        Spacer(Modifier.height(28.dp))
        Button(onClick = onRetry, modifier = Modifier.fillMaxWidth().heightIn(min = 52.dp)) { Text(stringResource(R.string.pair_try_again)) }
    }
}
