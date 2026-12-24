package com.syncliko.android.ui

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.text.format.Formatter
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.InsertDriveFile
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.rounded.ArrowDownward
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LongState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import com.syncliko.android.R
import com.syncliko.android.files.FileItem
import com.syncliko.android.files.FileLog
import com.syncliko.android.files.FileStatus
import com.syncliko.android.files.OpenFileActivity
import com.syncliko.android.files.UNKNOWN_TYPE
import com.syncliko.android.files.failureText
import com.syncliko.android.files.progressText
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.MacState
import com.syncliko.android.sync.MacStatus
import com.syncliko.android.sync.status

/** Files on their way and the last ones that are over. Not there at all while there are none. */
fun LazyListScope.fileItems(
    log: FileLog,
    controller: Controller,
    macs: List<MacState>,
    paused: Boolean,
    now: LongState,
    /** Null if there's no need to ask for notifications. */
    allowNotifications: (() -> Unit)?,
    declineNotifications: () -> Unit,
) {
    if (log.isEmpty) return
    val severalMacs = macs.size > 1
    item(key = "filesHeader") {
        SectionHeader(stringResource(R.string.files_title)) {
            if (log.underWay.size > 1) {
                TextButton(onClick = { controller.files.cancel(log.underWay.map { it.id }) }) { Text(stringResource(R.string.action_cancel_all)) }
            }
        }
    }
    items(log.underWay, key = { it.id }, contentType = { "underWay" }) { file ->
        FileUnderWay(file, macs.firstOrNull { it.id == file.macId }, severalMacs, paused, Modifier.animateItem()) {
            controller.files.cancel(listOf(file.id))
        }
    }
    items(log.over, key = { it.id }, contentType = { "over" }) { file ->
        FileThatIsOver(file, severalMacs, now, Modifier.animateItem()) { controller.files.forget(file.id) }
    }
    if (allowNotifications != null) {
        item(key = "filesNotifications") {
            IconRow(
                Icons.Rounded.Notifications,
                stringResource(R.string.files_allow_notifications),
                stringResource(R.string.files_allow_notifications_sub),
                onClick = allowNotifications,
            ) {
                IconButton(onClick = declineNotifications) {
                    Icon(Icons.Rounded.Close, stringResource(R.string.action_dismiss), tint = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}

@Composable
private fun FileUnderWay(file: FileItem, mac: MacState?, severalMacs: Boolean, paused: Boolean, modifier: Modifier, onCancel: () -> Unit) {
    val isMoving = file.status == FileStatus.MOVING
    val caption = when {
        isMoving -> progressText(LocalContext.current, file) + " · " + direction(file, severalMacs)
        // It won't go on by itself.
        mac?.status == MacStatus.OFF || mac?.status == MacStatus.NEEDS_PAIRING -> shortStatus(mac)
        paused -> stringResource(R.string.file_waiting_resume)
        mac?.status == MacStatus.PAUSED_THERE -> stringResource(R.string.status_paused_on_mac, file.mac)
        mac?.status == MacStatus.CONNECTED -> stringResource(R.string.file_waiting_turn)
        else -> stringResource(R.string.file_waiting, file.mac)
    }
    FileRow(file, caption, modifier, onClick = null, below = {
        // One that waits in the middle shows how far it got.
        val size = file.size ?: 0
        when {
            size > 0 && (isMoving || file.bytes > 0) ->
                LinearProgressIndicator(progress = { file.bytes.toFloat() / size }, Modifier.fillMaxWidth().padding(top = 6.dp))
            isMoving && file.size == null -> LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 6.dp))
        }
    }) {
        IconButton(onClick = onCancel) {
            Icon(Icons.Rounded.Close, stringResource(R.string.file_cancel, file.name), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@Composable
private fun FileThatIsOver(file: FileItem, severalMacs: Boolean, now: LongState, modifier: Modifier, onRemove: () -> Unit) {
    val context = LocalContext.current
    val messenger = LocalMessenger.current
    val shareFailed = stringResource(R.string.file_gone)
    val open = file.location?.let { location -> { context.startActivity(OpenFileActivity.intent(context, location.toUri())) } }
    val caption = if (file.status == FileStatus.DONE) {
        listOfNotNull(
            direction(file, severalMacs),
            file.size?.let { Formatter.formatShortFileSize(context, it) },
            timeAgo(file.at, now.longValue),
        ).joinToString(" · ")
    } else {
        failureText(context, file)
    }
    FileRow(file, caption, modifier, onClick = open) {
        var isOpen by remember { mutableStateOf(false) }

        @Composable
        fun entry(text: Int, icon: ImageVector, action: () -> Unit) = DropdownMenuItem(
            text = { Text(stringResource(text)) },
            leadingIcon = { Icon(icon, null) },
            onClick = {
                isOpen = false
                action()
            },
        )

        Box {
            IconButton(onClick = { isOpen = true }) {
                Icon(Icons.Rounded.MoreVert, stringResource(R.string.history_more), tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            DropdownMenu(expanded = isOpen, onDismissRequest = { isOpen = false }) {
                if (open != null) {
                    entry(R.string.action_open, Icons.AutoMirrored.Rounded.OpenInNew, open)
                    entry(R.string.file_share, Icons.Rounded.Share) { if (!share(context, file.location.toUri())) messenger.show(shareFailed) }
                }
                entry(R.string.file_remove, Icons.Rounded.Close, onRemove)
            }
        }
    }
}

@Composable
private fun direction(file: FileItem, severalMacs: Boolean): String = when {
    file.received && severalMacs -> stringResource(R.string.history_from, file.mac)
    file.received -> stringResource(R.string.history_from_mac)
    severalMacs -> stringResource(R.string.history_to, file.mac)
    else -> stringResource(R.string.history_to_mac)
}

@Composable
private fun FileRow(
    file: FileItem,
    caption: String,
    modifier: Modifier,
    onClick: (() -> Unit)?,
    below: @Composable () -> Unit = {},
    trailing: @Composable () -> Unit,
) {
    val hasFailed = file.status.isOver && file.status != FileStatus.DONE
    Surface(color = MaterialTheme.colorScheme.surfaceContainerLow, shape = MaterialTheme.shapes.medium, modifier = modifier.fillMaxWidth()) {
        Row(
            Modifier
                .then(if (onClick != null) Modifier.clickable(onClickLabel = stringResource(R.string.action_open), onClick = onClick) else Modifier)
                .padding(start = 14.dp, top = 12.dp, bottom = 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(
                Modifier.size(48.dp).background(MaterialTheme.colorScheme.secondaryContainer, MaterialTheme.shapes.small),
                contentAlignment = Alignment.Center,
            ) { Icon(Icons.AutoMirrored.Rounded.InsertDriveFile, null, tint = MaterialTheme.colorScheme.onSecondaryContainer) }
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                // The end of a name says as much as its beginning.
                Text(file.name, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.bodyLarge)
                val color = if (hasFailed) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    val icon = if (hasFailed) Icons.Rounded.ErrorOutline else if (file.received) Icons.Rounded.ArrowDownward else Icons.Rounded.ArrowUpward
                    Icon(icon, null, Modifier.size(14.dp), tint = color)
                    Text(caption, style = MaterialTheme.typography.labelMedium, color = color, maxLines = 2, overflow = TextOverflow.Ellipsis)
                }
                below()
            }
            trailing()
        }
    }
}

/** Returns false if there's nothing to share any more. */
private fun share(context: Context, file: Uri): Boolean = runCatching {
    // Null once the file is gone.
    val type = context.contentResolver.getType(file) ?: return false
    val send = Intent(Intent.ACTION_SEND)
        .setType(type.ifEmpty { UNKNOWN_TYPE })
        .putExtra(Intent.EXTRA_STREAM, file)
        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
    context.startActivity(Intent.createChooser(send, null))
}.isSuccess
