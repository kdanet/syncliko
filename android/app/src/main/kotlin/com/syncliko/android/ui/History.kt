package com.syncliko.android.ui

import android.content.Intent
import android.graphics.ImageDecoder
import android.net.Uri
import android.text.format.DateUtils
import android.text.format.Formatter
import android.util.LruCache
import androidx.compose.foundation.Image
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Notes
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Image
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.PushPin
import androidx.compose.material.icons.rounded.Schedule
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.LongState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.syncliko.android.R
import com.syncliko.android.core.ClipSearch
import com.syncliko.android.core.HistoryItem
import com.syncliko.android.sync.Controller
import com.syncliko.android.sync.SendResult
import com.syncliko.android.sync.deviceNames
import com.syncliko.protocol.ClipKind
import com.syncliko.protocol.SynclikoProtocol
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.io.File

/** Everything the Recent list needs, shared by the phone and the two-pane layout. */
@Stable
class HistoryListState(
    val items: List<HistoryItem>,
    val total: Int,
    val clearable: Boolean,
    val hideSecrets: Boolean,
    val severalDevices: Boolean,
    val now: LongState,
    val query: String?,
    /** For clips that have the words of the search further down: what is around them. By [HistoryItem.key]. */
    val excerpts: Map<String, String>,
    val onQuery: (String?) -> Unit,
    /** The user just opened the search. (Scrolling back to the field mustn't bring the keyboard up again.) */
    val focusSearch: Boolean,
    val onSearchFocused: () -> Unit,
    val onCopy: (HistoryItem) -> Unit,
    val onDelete: (HistoryItem) -> Unit,
    val onClear: () -> Unit,
    val onPin: (HistoryItem) -> Unit,
    val onOpen: (HistoryItem) -> Unit,
    val imageFile: (HistoryItem) -> File?,
)

@Composable
fun rememberHistoryList(controller: Controller): HistoryListState {
    val history by controller.history.collectAsStateWithLifecycle()
    val hideSecrets by controller.hideSecrets.collectAsStateWithLifecycle()
    val devices by controller.devices.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val feedback = LocalFeedback.current
    val messenger = LocalMessenger.current
    val copied = stringResource(R.string.history_copied)
    val copyFailed = stringResource(R.string.history_copy_failed)
    val deleted = stringResource(R.string.history_deleted)
    val cleared = stringResource(R.string.history_cleared)
    val undo = stringResource(R.string.action_undo)
    val openFailed = stringResource(R.string.history_open_failed)
    var query by rememberSaveable { mutableStateOf<String?>(null) }
    var focusSearch by remember { mutableStateOf(false) }
    // Nothing left to search: a search left open would swallow the next clip that arrives.
    LaunchedEffect(history.isEmpty()) { if (history.isEmpty()) query = null }

    // One clock for all rows ("5 min. ago"), ticking only while the screen is visible.
    val now = remember { mutableLongStateOf(System.currentTimeMillis()) }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    LaunchedEffect(lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            while (true) {
                now.longValue = System.currentTimeMillis()
                delay(30_000)
            }
        }
    }
    LaunchedEffect(history) { now.longValue = System.currentTimeMillis() }

    val needle = remember(query) { ClipSearch.fold(ClipSearch.oneLine(query.orEmpty())) }
    // Looks through the long texts in the background, the shorter ones first. What was found shows while more is looked at.
    val excerpts = remember(needle) { mutableStateMapOf<String, String>() }
    LaunchedEffect(history, needle, hideSecrets) {
        if (needle.isEmpty()) return@LaunchedEffect
        val long = history.filter { it.isLong && !(hideSecrets && it.header.sensitive) && it.key !in excerpts && !ClipSearch.matches(it, needle) }
        // Not for every letter of a word.
        if (long.isNotEmpty()) delay(150)
        for (item in long.sortedBy { it.header.size }) {
            val file = controller.contentFile(item) ?: continue
            withContext(Dispatchers.IO) { runCatching { ClipSearch.excerpt(file.readText(), needle) }.getOrNull() }?.let { excerpts[item.key] = it }
        }
    }
    val found = excerpts.keys.toSet()
    val shown = remember(history, needle, hideSecrets, found) {
        // A search never looks inside hidden clips: finding one by its text would give the text away.
        val matching = if (needle.isEmpty()) history else history.filter {
            !(hideSecrets && it.header.sensitive) && (it.key in found || ClipSearch.matches(it, needle))
        }
        matching.sortedByDescending { it.pinned } // stable: newest first within each group
    }

    fun offerUndo(text: String, removed: List<HistoryItem>) = messenger.show(text, undo) { controller.undoRemoval(removed) }

    return HistoryListState(
        items = shown,
        total = history.size,
        clearable = history.any { !it.pinned },
        hideSecrets = hideSecrets,
        severalDevices = devices.size > 1,
        now = now,
        query = query,
        excerpts = excerpts,
        onQuery = {
            if (query == null && it != null) focusSearch = true
            query = it
        },
        focusSearch = focusSearch,
        onSearchFocused = { focusSearch = false },
        onCopy = { item ->
            controller.restore(item) { onClipboard, report ->
                when {
                    onClipboard -> messenger.show(copied)
                    report?.result == SendResult.SENT -> feedback.show(report)
                    else -> messenger.show(copyFailed)
                }
            }
        },
        onDelete = { item ->
            offerUndo(deleted, controller.deleteHistoryItem(item))
        },
        onClear = {
            query = null
            offerUndo(cleared, controller.clearHistory())
        },
        onPin = controller::togglePin,
        // The whole link, not the preview, which stops after a few hundred characters.
        onOpen = { item ->
            controller.readText(item) { link ->
                val uri = Uri.parse(link.trim()).normalizeScheme() // "HTTPS://…", as in many QR codes, matches no browser
                runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                    .onFailure { messenger.show(openFailed) }
            }
        },
        imageFile = controller::contentFile,
    )
}

fun LazyListScope.historyItems(state: HistoryListState) {
    item(key = "historyHeader") {
        SectionHeader(stringResource(R.string.history_title)) {
            if (state.total > 3 || state.query != null) {
                IconButton(onClick = { state.onQuery(if (state.query == null) "" else null) }) {
                    Icon(
                        if (state.query == null) Icons.Rounded.Search else Icons.Rounded.Close,
                        stringResource(if (state.query == null) R.string.history_search else R.string.history_search_close),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            if (state.clearable) TextButton(onClick = state.onClear) { Text(stringResource(R.string.history_clear)) }
        }
    }
    if (state.query != null && state.total > 0) {
        item(key = "historySearch") { SearchField(state.query, state) }
    }
    when {
        state.total == 0 -> item(key = "historyEmpty") { EmptyHistory() }
        state.items.isEmpty() -> item(key = "historyNothing") {
            Text(
                stringResource(R.string.history_nothing_found),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                textAlign = TextAlign.Center,
                modifier = Modifier.fillMaxWidth().padding(vertical = 32.dp),
            )
        }
        else -> items(state.items, key = { it.key }, contentType = { it.header.kind }) { item ->
            HistoryRow(item, state, Modifier.animateItem())
        }
    }
}

@Composable
private fun SearchField(query: String, state: HistoryListState) {
    val focus = remember { FocusRequester() }
    val focusManager = LocalFocusManager.current
    // The field owns its text. Fed back through the list, it would lag behind the keyboard and double letters.
    // Not saveable: the list would bring back the text of the previous search.
    val field = remember { TextFieldState(query) }
    LaunchedEffect(field) { snapshotFlow { field.text.toString() }.collect(state.onQuery) }
    LaunchedEffect(state.focusSearch) {
        if (!state.focusSearch) return@LaunchedEffect
        focus.requestFocus()
        state.onSearchFocused()
    }
    OutlinedTextField(
        state = field,
        placeholder = { Text(stringResource(R.string.history_search_hint)) },
        leadingIcon = { Icon(Icons.Rounded.Search, null) },
        lineLimits = TextFieldLineLimits.SingleLine,
        shape = MaterialTheme.shapes.large,
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        onKeyboardAction = { focusManager.clearFocus() },
        modifier = Modifier.fillMaxWidth().focusRequester(focus),
    )
}

@Composable
private fun HistoryRow(item: HistoryItem, state: HistoryListState, modifier: Modifier = Modifier) {
    val context = LocalContext.current
    var revealed by remember(item.key) { mutableStateOf(false) }
    val secret = item.header.sensitive && state.hideSecrets
    val hidden = secret && !revealed

    Surface(color = MaterialTheme.colorScheme.surfaceContainerLow, shape = MaterialTheme.shapes.medium, modifier = modifier.fillMaxWidth()) {
        Row(
            Modifier
                .clickable(onClickLabel = stringResource(R.string.history_copy)) { state.onCopy(item) }
                .padding(start = 14.dp, top = 12.dp, bottom = 12.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            ClipThumbnail(item, hidden, state.imageFile)
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = when {
                        hidden -> stringResource(R.string.history_secret)
                        item.header.kind == ClipKind.IMAGE ->
                            stringResource(R.string.history_image, Formatter.formatShortFileSize(context, item.header.size.toLong()))
                        item.key in state.excerpts -> state.excerpts.getValue(item.key)
                        item.preview.isEmpty() -> stringResource(R.string.history_blank)
                        item.header.kind == ClipKind.URL -> item.preview.removePrefix("https://")
                        else -> item.preview
                    },
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    style = MaterialTheme.typography.bodyLarge,
                    color = if (item.header.kind == ClipKind.URL && !hidden) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurface,
                )
                HistoryCaption(item, state)
            }
            HistoryMenu(item, state, secret, revealed, onReveal = { revealed = !revealed })
        }
    }
}

@Composable
private fun HistoryCaption(item: HistoryItem, state: HistoryListState) {
    val now = state.now
    val variant = MaterialTheme.colorScheme.onSurfaceVariant
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
        if (item.pinned) {
            Icon(Icons.Rounded.PushPin, stringResource(R.string.history_pinned), Modifier.size(14.dp), tint = MaterialTheme.colorScheme.primary)
        }
        Icon(
            when {
                item.received -> Icons.Rounded.Computer
                item.delivered -> Icons.Rounded.PhoneAndroid
                else -> Icons.Rounded.Schedule
            },
            null,
            Modifier.size(14.dp),
            tint = variant,
        )
        val age = now.longValue - item.at
        val where = when {
            item.received && item.from != null -> stringResource(R.string.history_from, item.from)
            item.received -> stringResource(R.string.history_received)
            item.delivered && item.deliveredTo.isNotEmpty() ->
                stringResource(R.string.history_to, deviceNames(LocalContext.current, item.deliveredTo))
            item.delivered -> stringResource(R.string.history_sent)
            // On its way, or for a device to appear.
            age < SynclikoProtocol.LATEST_MAX_AGE_MS -> stringResource(if (state.severalDevices) R.string.history_waiting_many else R.string.history_waiting)
            else -> stringResource(R.string.history_not_delivered)
        }
        Text("$where · ${timeAgo(item.at, now.longValue)}", style = MaterialTheme.typography.labelMedium, color = variant, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** "just now", "5 min. ago". With non-breaking spaces, so that a caption breaks before it and not inside. */
@Composable
fun timeAgo(at: Long, now: Long): String {
    val time = if (now - at < 60_000) {
        stringResource(R.string.history_just_now)
    } else {
        remember(at, now) { DateUtils.getRelativeTimeSpanString(at, now, DateUtils.MINUTE_IN_MILLIS, DateUtils.FORMAT_ABBREV_RELATIVE).toString() }
    }
    return time.replace(' ', '\u00A0')
}

@Composable
private fun HistoryMenu(item: HistoryItem, state: HistoryListState, secret: Boolean, revealed: Boolean, onReveal: () -> Unit) {
    var open by remember { mutableStateOf(false) }

    @Composable
    fun entry(text: Int, icon: ImageVector, action: () -> Unit) = DropdownMenuItem(
        text = { Text(stringResource(text)) },
        leadingIcon = { Icon(icon, null) },
        onClick = {
            open = false
            action()
        },
    )

    Box {
        IconButton(onClick = { open = true }) {
            Icon(Icons.Rounded.MoreVert, stringResource(R.string.history_more), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            entry(R.string.history_copy, Icons.Rounded.ContentCopy) { state.onCopy(item) }
            if (item.header.kind == ClipKind.URL && (!secret || revealed)) {
                entry(R.string.history_open, Icons.AutoMirrored.Rounded.OpenInNew) { state.onOpen(item) }
            }
            if (secret) entry(if (revealed) R.string.history_hide else R.string.history_show, if (revealed) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility, onReveal)
            entry(if (item.pinned) R.string.history_unpin else R.string.history_pin, Icons.Rounded.PushPin) { state.onPin(item) }
            entry(R.string.history_delete, Icons.Rounded.Delete) { state.onDelete(item) }
        }
    }
}

/** Decoded thumbnails by clip id; scrolling back to a photo doesn't decode it again. */
private val thumbnails = LruCache<String, ImageBitmap>(60)
private const val THUMBNAIL_PX = 160

private fun decodeThumbnail(file: File): ImageBitmap? = runCatching {
    // ImageDecoder applies the EXIF rotation and never holds the full-size photo in memory.
    ImageDecoder.decodeBitmap(ImageDecoder.createSource(file)) { decoder, info, _ ->
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        val shortest = minOf(info.size.width, info.size.height)
        if (shortest > THUMBNAIL_PX) {
            val scale = THUMBNAIL_PX.toFloat() / shortest
            decoder.setTargetSize((info.size.width * scale).toInt().coerceIn(1, 2_000), (info.size.height * scale).toInt().coerceIn(1, 2_000))
        }
    }.asImageBitmap()
}.getOrNull()

@Composable
private fun ClipThumbnail(item: HistoryItem, hidden: Boolean, imageFile: (HistoryItem) -> File?) {
    val image by produceState(thumbnails[item.key], item.key) {
        if (value != null || item.header.kind != ClipKind.IMAGE) return@produceState
        value = withContext(Dispatchers.IO) { imageFile(item)?.let(::decodeThumbnail) }?.also { thumbnails.put(item.key, it) }
    }
    val shape = MaterialTheme.shapes.small
    val bitmap = image
    if (bitmap != null && !hidden) {
        Image(bitmap, null, contentScale = ContentScale.Crop, modifier = Modifier.size(48.dp).clip(shape))
        return
    }
    Box(Modifier.size(48.dp).background(MaterialTheme.colorScheme.secondaryContainer, shape), contentAlignment = Alignment.Center) {
        Icon(
            when {
                item.header.sensitive -> Icons.Rounded.Key
                item.header.kind == ClipKind.URL -> Icons.Rounded.Link
                item.header.kind == ClipKind.IMAGE -> Icons.Rounded.Image
                else -> Icons.AutoMirrored.Rounded.Notes
            },
            null,
            tint = MaterialTheme.colorScheme.onSecondaryContainer,
        )
    }
}

@Composable
private fun EmptyHistory(modifier: Modifier = Modifier) {
    Column(
        modifier.fillMaxWidth().padding(vertical = 40.dp, horizontal = 24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Box(Modifier.size(64.dp).background(MaterialTheme.colorScheme.surfaceContainerHigh, CircleShape), contentAlignment = Alignment.Center) {
            Icon(Icons.AutoMirrored.Rounded.Notes, null, Modifier.size(28.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Text(stringResource(R.string.history_empty_title), style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Medium)
        Text(
            stringResource(R.string.history_empty_body),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = TextAlign.Center,
        )
    }
}
