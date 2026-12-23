package com.syncliko.android.ui

import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.toSize
import com.syncliko.android.R
import com.syncliko.android.sync.ConnectionProblem
import com.syncliko.transport.SyncClient

/** The app's window, which in split screen or a pop-up view is smaller than the screen. */
@Composable
fun windowSize(): DpSize = with(LocalDensity.current) { LocalWindowInfo.current.containerSize.toSize().toDpSize() }

/** Width classes following Material guidance (Fold cover screen ≈ compact, unfolded ≈ medium/expanded). */
enum class WidthClass { COMPACT, MEDIUM, EXPANDED }

@Composable
fun rememberWidthClass(): WidthClass {
    val width = windowSize().width
    return when {
        width < 600.dp -> WidthClass.COMPACT
        width < 840.dp -> WidthClass.MEDIUM
        else -> WidthClass.EXPANDED
    }
}

/** Horizontal padding that grows with the screen so content never hugs the edges. */
val WidthClass.gutter: Dp
    get() = when (this) {
        WidthClass.COMPACT -> 16.dp
        WidthClass.MEDIUM -> 24.dp
        WidthClass.EXPANDED -> 32.dp
    }

/** A header that opens and closes what's below it, and says so to TalkBack. */
@Composable
fun Modifier.expandable(expanded: Boolean, onClick: () -> Unit): Modifier {
    val state = stringResource(if (expanded) R.string.state_expanded else R.string.state_collapsed)
    return clickable(role = Role.Button, onClick = onClick).semantics { stateDescription = state }
}

@Composable
fun SectionCard(
    modifier: Modifier = Modifier,
    color: Color = MaterialTheme.colorScheme.surfaceContainerLow,
    contentPadding: Dp = 20.dp,
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(color = color, shape = MaterialTheme.shapes.large, modifier = modifier.fillMaxWidth()) {
        Column(Modifier.padding(contentPadding), verticalArrangement = Arrangement.spacedBy(14.dp), content = content)
    }
}

@Composable
fun SectionHeader(text: String, modifier: Modifier = Modifier, trailing: @Composable RowScope.() -> Unit = {}) {
    Row(modifier.fillMaxWidth().heightIn(min = 48.dp).padding(start = 4.dp, top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
        Text(
            text,
            style = MaterialTheme.typography.titleSmall,
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier.weight(1f).semantics { heading() },
        )
        trailing()
    }
}

/** A tappable row with a leading tinted icon, used across cards. */
@Composable
fun IconRow(
    icon: ImageVector,
    title: String,
    subtitle: String? = null,
    iconTint: Color = MaterialTheme.colorScheme.onSecondaryContainer,
    iconBackground: Color = MaterialTheme.colorScheme.secondaryContainer,
    onClick: (() -> Unit)? = null,
    trailing: @Composable RowScope.() -> Unit = {},
) {
    Row(
        Modifier
            .fillMaxWidth()
            .clip(MaterialTheme.shapes.small)
            .heightIn(min = 48.dp)
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(Modifier.size(40.dp).background(iconBackground, CircleShape), contentAlignment = Alignment.Center) {
            Icon(icon, null, Modifier.size(20.dp), tint = iconTint)
        }
        Spacer(Modifier.width(14.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, color = MaterialTheme.colorScheme.onSurface)
            if (subtitle != null) {
                Text(subtitle, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        trailing()
    }
}

/** Status dot. The infinite animation exists only while pulsing, so an idle screen renders no frames. */
@Composable
fun StatusDot(color: Color, pulsing: Boolean, size: Dp = 10.dp) {
    val alpha = if (pulsing) {
        rememberInfiniteTransition(label = "pulse")
            .animateFloat(1f, 0.3f, infiniteRepeatable(tween(850), RepeatMode.Reverse), label = "alpha").value
    } else {
        1f
    }
    Box(Modifier.size(size).alpha(alpha).background(color, CircleShape))
}

/** What the status card and Settings say about the connection. */
enum class SyncStatus { CONNECTED, PAUSED, PAUSED_ON_MAC, CONNECTING, OFFLINE, NEEDS_PAIRING }

/**
 * The client alternates between trying and waiting while the Mac is away. That's one state for the user, "offline":
 * only the first attempt shows as connecting, or the card would flip every second.
 */
fun syncStatus(state: SyncClient.State, paused: Boolean, problem: ConnectionProblem): SyncStatus = when {
    paused -> SyncStatus.PAUSED
    state is SyncClient.State.Connected -> if (state.peer.paused == true) SyncStatus.PAUSED_ON_MAC else SyncStatus.CONNECTED
    problem != ConnectionProblem.NONE -> SyncStatus.NEEDS_PAIRING
    state is SyncClient.State.Waiting || (state is SyncClient.State.Connecting && state.attempt > 1) -> SyncStatus.OFFLINE
    else -> SyncStatus.CONNECTING
}
