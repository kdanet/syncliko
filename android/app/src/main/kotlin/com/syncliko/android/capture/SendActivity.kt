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
import com.syncliko.android.R
import com.syncliko.android.SynclikoApp
import com.syncliko.android.core.ClipContent
import com.syncliko.android.sync.SendResult
import com.syncliko.android.ui.toast

/**
 * Invisible activity behind "Send to Mac" in the text-selection menu (`PROCESS_TEXT`) and the share
 * sheet (`SEND`, text or image). Hands the content over, tells how it went in a toast and finishes. It stays that
 * long because without the notification permission Android shows toasts only while an app is in front.
 */
class SendActivity : Activity() {
    private val controller get() = (application as SynclikoApp).controller
    private val main = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        noTransition(open = true)
        val intent = intent ?: return close()
        val bridge = controller.clipboard
        when (intent.action) {
            Intent.ACTION_PROCESS_TEXT -> {
                share(RESULT_TIMEOUT_MS) { bridge.textClip(intent.getCharSequenceExtra(Intent.EXTRA_PROCESS_TEXT)?.toString().orEmpty()) }
            }
            Intent.ACTION_SEND -> {
                val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString().orEmpty()
                @Suppress("DEPRECATION")
                val uri = (if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java) else intent.getParcelableExtra(Intent.EXTRA_STREAM))
                    ?.takeIf(::isForeignContentUri)
                // With a link, the "image" is only its preview.
                if (uri == null || (text.isNotEmpty() && intent.type?.startsWith("text/") == true)) {
                    share(RESULT_TIMEOUT_MS) { bridge.textClip(text) }
                    return
                }
                // The right to read the image ends with this activity, so it stays until the image is read. An app
                // that takes too long (downloading it first?) doesn't get to block the screen, though.
                share(READ_TIMEOUT_MS) {
                    val image = bridge.readImage(uri, typeHint = intent.type)
                    when {
                        image != ClipContent.Unsupported -> image
                        text.isNotEmpty() -> bridge.textClip(text)
                        else -> bridge.readTextFile(uri)
                    }
                }
            }
            else -> close()
        }
    }

    private fun share(timeoutMs: Long, read: () -> ClipContent) {
        val app = applicationContext
        letTouchesThrough()
        main.postDelayed(::close, timeoutMs)
        controller.share(read) { result ->
            toast(app, result, controller.mac.value?.name ?: "Mac")
            confirm(result, ::close)
        }
    }

    override fun onDestroy() {
        main.removeCallbacksAndMessages(null)
        super.onDestroy()
    }

    /** Only content:// URIs from other apps: never files, never our own provider (confused deputy). */
    private fun isForeignContentUri(uri: Uri) =
        uri.scheme == ContentResolver.SCHEME_CONTENT && uri.authority?.substringAfterLast('@') != "$packageName.clips"

    private fun close() {
        if (isFinishing) return
        finish()
        noTransition(open = false)
    }

    private companion object {
        const val READ_TIMEOUT_MS = 10_000L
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
        controller.sendCurrentClipboard(force = true) { result ->
            toast(app, result, controller.mac.value?.name ?: "Mac")
            confirm(result, ::close)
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

/** Quick Settings tile: one tap sends the phone's clipboard to the Mac. */
class ClipboardTileService : TileService() {
    private val controller get() = (application as SynclikoApp).controller

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            val mac = controller.mac.value
            state = when {
                mac == null -> Tile.STATE_UNAVAILABLE
                controller.isConnected -> Tile.STATE_ACTIVE
                else -> Tile.STATE_INACTIVE
            }
            subtitle = when {
                mac == null -> getString(R.string.tile_not_paired)
                controller.isConnected -> mac.name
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
