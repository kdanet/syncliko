package com.syncliko.android.files

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.SystemClock
import android.text.format.Formatter
import androidx.core.app.NotificationCompat
import androidx.core.net.toUri
import com.syncliko.android.R
import com.syncliko.android.sync.AnswerReceiver
import com.syncliko.android.sync.BRAND_COLOR
import com.syncliko.android.ui.MainActivity

/** Tells that a file has arrived, or that one couldn't be sent or received. */
class FileNotifications(private val context: Context) {
    private val notifications = context.getSystemService(NotificationManager::class.java)
    private var toldAt = 0L

    fun tell(file: FileItem) {
        val title = when (file.status) {
            FileStatus.DONE -> if (file.received) file.name else return
            // By the user, on the other device.
            FileStatus.CANCELLED -> return
            else -> context.getString(if (file.received) R.string.notif_file_not_received else R.string.notif_file_not_sent, file.name)
        }
        val text = if (file.status == FileStatus.DONE) context.getString(R.string.notif_file_received, file.mac) else failureText(context, file)
        createChannel(context)
        // Of ten photos that arrive one after the other, only the first makes a sound.
        val now = SystemClock.elapsedRealtime()
        val isQuiet = toldAt != 0L && now - toldAt < QUIET_MS
        toldAt = now
        shown().sortedBy { it.postTime }.dropLast(SHOWN - 1).forEach { notifications.cancel(it.tag, FILE_ID) }
        post(file.id, base(title, text).setSilent(isQuiet).setContentIntent(contentIntent(file)).build())
        // Bundles them. With only one there, Android shows just that one.
        post(SUMMARY, base(context.getString(R.string.files_title), null).setGroupSummary(true).setSilent(true).setContentIntent(openApp()).build())
    }

    /** A server has a file for this phone. It gets a notification of its own kind: this one waits for an answer. */
    fun ask(file: FileItem) {
        createChannel(context)
        val size = file.size?.let { " · " + Formatter.formatShortFileSize(context, it) }.orEmpty()
        val notification = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_tile)
            .setContentTitle(context.getString(R.string.notif_file_asking, file.mac))
            .setContentText(file.name + size)
            .setColor(BRAND_COLOR)
            .setContentIntent(openApp())
            .addAction(R.drawable.ic_tile, context.getString(R.string.action_accept), AnswerReceiver.allowFile(context, file.id))
            .addAction(R.drawable.ic_tile, context.getString(R.string.action_decline), AnswerReceiver.declineFile(context, file.id))
            .build()
        runCatching { notifications.notify(file.id, QUESTION_ID, notification) }
    }

    fun dismissQuestion(id: String) = notifications.cancel(id, QUESTION_ID)

    fun dismiss(id: String) {
        notifications.cancel(id, FILE_ID)
        // Without any files the bundle would stay as an empty notification. This one may still be listed for a moment.
        if (shown().none { it.tag != id }) notifications.cancel(SUMMARY, FILE_ID)
    }

    /** Those about a single file. */
    private fun shown() = notifications.activeNotifications.filter { it.id == FILE_ID && it.tag != SUMMARY }

    private fun base(title: String, text: String?) = NotificationCompat.Builder(context, CHANNEL)
        .setSmallIcon(R.drawable.ic_tile)
        .setContentTitle(title)
        .setContentText(text)
        .setColor(BRAND_COLOR)
        .setGroup(CHANNEL)
        .setAutoCancel(true)

    private fun contentIntent(file: FileItem): PendingIntent {
        val location = file.location ?: return openApp()
        return PendingIntent.getActivity(context, 0, OpenFileActivity.intent(context, location.toUri()), PendingIntent.FLAG_IMMUTABLE)
    }

    private fun openApp() = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)

    private fun post(tag: String, notification: Notification) {
        runCatching { notifications.notify(tag, FILE_ID, notification) }
    }

    companion object {
        const val CHANNEL = "files"
        /** 1 is the status, 2 are the problems of a device, 5 is what comes from networks. */
        private const val FILE_ID = 3
        private const val QUESTION_ID = 4
        private const val SUMMARY = "summary"
        private const val QUIET_MS = 10_000L
        /** With 50 Android drops whatever else an app has to tell, also about a device that has to be paired again. */
        private const val SHOWN = 20

        fun createChannel(context: Context) {
            val channel = NotificationChannel(CHANNEL, context.getString(R.string.files_title), NotificationManager.IMPORTANCE_DEFAULT)
                .apply { description = context.getString(R.string.files_channel_desc) }
            context.getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }
}

/** "12 MB of 80 MB" */
fun progressText(context: Context, file: FileItem): String {
    val bytes = Formatter.formatShortFileSize(context, file.bytes)
    return if (file.size == null) bytes else context.getString(R.string.file_progress, bytes, Formatter.formatShortFileSize(context, file.size))
}

/** Why a file didn't make it. */
fun failureText(context: Context, file: FileItem): String = when (file.status) {
    FileStatus.CANCELLED -> context.getString(R.string.file_cancelled, file.mac)
    FileStatus.NO_SPACE -> if (file.received) context.getString(R.string.files_no_space_here) else context.getString(R.string.file_no_space_there, file.mac)
    FileStatus.CHANGED -> context.getString(R.string.file_changed)
    FileStatus.UNREADABLE -> context.getString(R.string.file_unreadable)
    FileStatus.UNSUPPORTED -> context.getString(R.string.files_update, file.mac)
    FileStatus.INTERRUPTED -> context.getString(R.string.file_interrupted)
    else -> context.getString(if (file.received) R.string.file_failed_receiving else R.string.file_failed_sending)
}
