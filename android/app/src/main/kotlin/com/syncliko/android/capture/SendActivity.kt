package com.syncliko.android.capture

import android.app.Activity
import android.app.PendingIntent
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import android.view.HapticFeedbackConstants
import android.view.WindowManager
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.syncliko.android.R
import com.syncliko.android.SynclikoApp
import com.syncliko.android.core.ClipContent
import com.syncliko.android.files.SharedAs
import com.syncliko.android.files.isPreview
import com.syncliko.android.files.nameAndSize
import com.syncliko.android.files.sharedAs
import com.syncliko.android.sync.SendResult
import com.syncliko.android.sync.deviceNames
import com.syncliko.android.ui.SendFiles
import com.syncliko.android.ui.SynclikoTheme
import com.syncliko.android.ui.toast
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Behind "Send to my devices" in the text-selection menu (`PROCESS_TEXT`) and the share sheet (`SEND`, `SEND_MULTIPLE`). Text and an
 * image go like a copy, to every device; everything else is a file for one of them. Invisible as long as there's nothing to ask or
 * to wait for. Tells how it went in a toast and finishes. It stays that long because without the notification permission
 * Android shows toasts only while an app is in front.
 */
class SendActivity : ComponentActivity() {
    private val controller get() = (application as SynclikoApp).controller
    private val main = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        noTransition(open = true)
        // Only this window: a dialog has its own.
        letTouchesThrough()
        when (intent?.action) {
            Intent.ACTION_PROCESS_TEXT -> shareText(intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString().orEmpty())
            Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> {
                val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString().orEmpty()
                val streams = sharedStreams(intent).filter(::isForeignContentUri)
                when (sharedAs(intent.action == Intent.ACTION_SEND, intent.type, text.isNotEmpty(), streams.size)) {
                    SharedAs.TEXT -> shareText(text)
                    SharedAs.TEXT_OR_FILE -> shareStreams(streams) { shareTextWithPreview(text, streams.single()) }
                    SharedAs.STREAMS -> shareStreams(streams) { streams.size == 1 && shareImage(streams.single()) }
                    SharedAs.NOTHING -> {
                        Toast.makeText(applicationContext, R.string.share_nothing, Toast.LENGTH_SHORT).show()
                        close()
                    }
                }
            }
            else -> close()
        }
    }

    private fun shareText(text: String) = share { controller.clipboard.textClip(text) }

    private fun shareStreams(streams: List<Uri>, asClip: suspend () -> Boolean) = setContent {
        val dynamicColor by controller.dynamicColor.collectAsStateWithLifecycle()
        SynclikoTheme(dynamicColor) {
            SendFiles(controller, streams, asClip) { message ->
                if (message != null) Toast.makeText(applicationContext, message, Toast.LENGTH_LONG).show()
                close()
            }
        }
    }

    /** Returns false if the stream is what the user means, and has to go as a file. */
    private suspend fun shareTextWithPreview(text: String, stream: Uri): Boolean {
        val isFile = withContext(Dispatchers.IO) { !isPreview(controller.clipboard.mimeOf(stream), contentResolver.nameAndSize(stream).first) }
        if (isFile) return false
        if (!isFinishing) shareText(text) // else the user got tired of waiting
        return true
    }

    /** Returns false if it isn't an image, or one that has to go as a file. */
    private suspend fun shareImage(stream: Uri): Boolean {
        val image = withContext(Dispatchers.IO) { controller.clipboard.readSharedImage(stream, typeHint = intent.type) }
        if (image !is ClipContent.Ready) return false
        if (!isFinishing) share { image }
        return true
    }

    private fun share(read: () -> ClipContent) {
        val app = applicationContext
        main.postDelayed(::close, RESULT_TIMEOUT_MS)
        controller.share(read) { report ->
            toast(app, report)
            confirm(report.result, ::close)
        }
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun sharedStreams(intent: Intent): List<Uri> {
        val isSingle = intent.action == Intent.ACTION_SEND
        return when {
            isSingle && Build.VERSION.SDK_INT >= 33 -> listOfNotNull(intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java))
            isSingle -> listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Build.VERSION.SDK_INT >= 33 -> intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
            else -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
        }
    }

    /** Only content:// URIs from other apps: never files, never our own provider (confused deputy). */
    private fun isForeignContentUri(uri: Uri) =
        uri.scheme == ContentResolver.SCHEME_CONTENT && uri.authority?.substringAfterLast('@') != "$packageName.clips"

    private fun close() {
        if (isFinishing) return
        finish()
        noTransition(open = false)
    }
}

/** The send activities don't wait for a result longer than this. */
private const val RESULT_TIMEOUT_MS = 2_600L

/**
 * Felt, not only seen: the toast may be covered by the finger. Only an attached window can vibrate, and the result is
 * often faster than the window; a posted action waits for it.
 */
private fun Activity.confirm(result: SendResult, close: () -> Unit) {
    val view = window.decorView
    view.post {
        if (result == SendResult.SENT) view.performHapticFeedback(HapticFeedbackConstants.CONFIRM)
        close()
    }
}

/** An invisible window must not swallow taps meant for the app below while it waits. */
private fun Activity.letTouchesThrough() =
    window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)

/**
 * Not exported: only our tile and notification can start it. Android lets apps read the clipboard only
 * while focused, so it takes it in [onWindowFocusChanged]. The rest happens in the background, and it only stays for the
 * toast with the result (see [SendActivity]).
 */
class ClipboardSendActivity : Activity() {
    private val controller get() = (application as SynclikoApp).controller
    private var handled = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        noTransition(open = true)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || handled) return
        handled = true
        val app = applicationContext
        letTouchesThrough()
        window.decorView.postDelayed(::close, RESULT_TIMEOUT_MS)
        controller.sendCurrentClipboard(force = true) { report ->
            toast(app, report)
            confirm(report.result, ::close)
        }
    }

    private fun close() {
        if (isFinishing) return
        finish()
        noTransition(open = false)
    }

    companion object {
        fun intent(context: Context) = Intent(context, ClipboardSendActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
    }
}

private fun Activity.noTransition(open: Boolean) {
    if (Build.VERSION.SDK_INT >= 34) {
        overrideActivityTransition(if (open) Activity.OVERRIDE_TRANSITION_OPEN else Activity.OVERRIDE_TRANSITION_CLOSE, 0, 0)
    } else {
        @Suppress("DEPRECATION")
        overridePendingTransition(0, 0)
    }
}

/** Quick Settings tile: one tap sends the phone's clipboard to every device. */
class ClipboardTileService : TileService() {
    private val controller get() = (application as SynclikoApp).controller

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            val devices = controller.devices.value
            val connected = devices.filter { it.isConnected }
            state = when {
                devices.isEmpty() -> Tile.STATE_UNAVAILABLE
                connected.isNotEmpty() -> Tile.STATE_ACTIVE
                else -> Tile.STATE_INACTIVE
            }
            subtitle = when {
                devices.isEmpty() -> getString(R.string.tile_not_paired)
                connected.isNotEmpty() -> deviceNames(this@ClipboardTileService, connected.map { it.label })
                devices.none { it.enabled } -> getString(R.string.tile_off)
                else -> getString(R.string.tile_offline)
            }
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = ClipboardSendActivity.intent(this)
        if (Build.VERSION.SDK_INT >= 34) {
            startActivityAndCollapse(PendingIntent.getActivity(this, 2, intent, PendingIntent.FLAG_IMMUTABLE))
        } else {
            @Suppress("DEPRECATION", "StartActivityAndCollapseDeprecated")
            startActivityAndCollapse(intent)
        }
    }
}
