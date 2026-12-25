package com.syncliko.android.sync

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import androidx.core.app.NotificationCompat
import com.syncliko.android.R
import com.syncliko.android.SynclikoApp
import com.syncliko.android.core.HistoryItem
import com.syncliko.android.ui.MainActivity
import com.syncliko.protocol.ClipKind

/** A server asks for the clipboard. */
data class Asking(val id: String, val name: String, /** What it would get is marked as a password or the like. */ val isSecret: Boolean)

/** What other devices want to tell or to know: somebody was added, a server has copied something or asks for the clipboard. */
class NetworkAlerts(private val context: Context) {
    private val notifications = context.getSystemService(NotificationManager::class.java)

    /** Whoever has a stolen device could add another one, so everybody hears of it. */
    fun joined(id: String, name: String, by: String) =
        post("joined $id", builder(context.getString(R.string.notif_joined, name), context.getString(R.string.notif_joined_by, by)))

    fun offered(item: HistoryItem, from: String) {
        val text = when {
            item.header.sensitive -> context.getString(R.string.history_secret)
            item.header.kind == ClipKind.IMAGE -> context.getString(R.string.notif_offered_image)
            else -> item.preview
        }
        // One for each device: only the latest matters.
        post(
            "offered $from",
            builder(context.getString(R.string.notif_offered, from), text)
                .addAction(R.drawable.ic_tile, context.getString(R.string.history_copy), AnswerReceiver.copy(context, item.key, "offered $from")),
        )
    }

    fun asked(asking: Asking) {
        val tag = "asked ${asking.id}"
        fun action(text: Int, answer: String) = NotificationCompat.Action(R.drawable.ic_tile, context.getString(text), AnswerReceiver.give(context, asking.id, answer))
        post(
            tag,
            builder(context.getString(R.string.asks_title, asking.name), context.getString(if (asking.isSecret) R.string.asks_secret else R.string.asks_body))
                .addAction(action(R.string.asks_once, AnswerReceiver.ONCE))
                .addAction(action(R.string.asks_ten_minutes, AnswerReceiver.TEN_MINUTES))
                .addAction(action(R.string.asks_no, AnswerReceiver.NO)),
        )
    }

    fun answered(id: String) = dismiss("asked $id")
    fun dismiss(tag: String) = notifications.cancel(tag, ID)

    private fun builder(title: String, text: String) = NotificationCompat.Builder(context, CHANNEL)
        .setSmallIcon(R.drawable.ic_tile)
        .setContentTitle(title)
        .setContentText(text)
        .setStyle(NotificationCompat.BigTextStyle().bigText(text))
        .setColor(BRAND_COLOR)
        .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)
        .setContentIntent(PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        .setAutoCancel(true)

    private fun post(tag: String, notification: NotificationCompat.Builder) {
        notifications.createNotificationChannel(
            NotificationChannel(CHANNEL, context.getString(R.string.net_channel), NotificationManager.IMPORTANCE_DEFAULT)
                .apply { description = context.getString(R.string.net_channel_desc) },
        )
        runCatching { notifications.notify(tag, ID, notification.build()) }
    }

    private companion object {
        const val CHANNEL = "devices"
        const val ID = 5
    }
}

/** The buttons of these notifications. Not exported. */
class AnswerReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val controller = (context.applicationContext as SynclikoApp).controller
        val id = intent.data?.fragment ?: return
        when (val action = intent.action) {
            ALLOW_FILE, DECLINE_FILE -> {
                controller.files.answered(id)
                if (action == ALLOW_FILE) controller.files.allow(id) else controller.files.cancel(listOf(id))
            }
            COPY -> {
                controller.copyOffered(id)
                intent.getStringExtra(TAG)?.let(controller::dismissAlert)
            }
            ONCE, TEN_MINUTES, NO -> controller.give(id, yes = action != NO, forTenMinutes = action == TEN_MINUTES)
        }
    }

    companion object {
        private const val ALLOW_FILE = "allowFile"
        private const val DECLINE_FILE = "declineFile"
        private const val COPY = "copy"
        const val ONCE = "once"
        const val TEN_MINUTES = "tenMinutes"
        const val NO = "no"
        private const val TAG = "tag"

        /** The id is in the address, and not an extra: two intents that differ only in extras are one and the same to Android. */
        private fun intent(context: Context, action: String, id: String, more: Intent.() -> Unit = {}) = PendingIntent.getBroadcast(
            context, 0,
            Intent(context, AnswerReceiver::class.java).setAction(action).setData(Uri.fromParts("syncliko-answer", "", id)).apply(more),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        fun allowFile(context: Context, id: String) = intent(context, ALLOW_FILE, id)
        fun declineFile(context: Context, id: String) = intent(context, DECLINE_FILE, id)
        fun copy(context: Context, key: String, tag: String) = intent(context, COPY, key) { putExtra(TAG, tag) }
        fun give(context: Context, id: String, answer: String) = intent(context, answer, id)
    }
}
