package com.syncliko.android.sync

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.core.app.NotificationCompat
import com.syncliko.android.R
import com.syncliko.android.ui.MainActivity

/**
 * Notifications about what the user must fix: a device that has to be paired again, or this phone's broken key. Only where the
 * status notification doesn't tell about it: there is none while the accessibility service hosts sync, and with
 * several devices it speaks for the ones that work.
 */
class ProblemAlerts(private val context: Context) {
    private val notifications = context.getSystemService(NotificationManager::class.java)
    /** Ids of the devices with an alert, and [PHONE_KEY]. Null at first: an earlier process may have left some behind. */
    private var shown: Set<String>? = null

    fun update(devices: List<DeviceState>, hasStatusNotification: Boolean, phoneKeyBroken: Boolean) {
        val before = shown ?: (devices.map { it.id } + PHONE_KEY).toSet()
        val wanted = when {
            !phoneKeyBroken -> alertedDevices(devices, hasStatusNotification, before)
            hasStatusNotification -> emptySet()
            else -> setOf(PHONE_KEY)
        }
        shown = wanted
        (before - wanted).forEach { notifications.cancel(it, ALERT_ID) }
        for (id in wanted - before) {
            // The only device is lost with the key, so that's what to say.
            val device = devices.firstOrNull { it.id == id } ?: devices.singleOrNull()
            post(id, if (device != null) context.getString(R.string.alert_title, device.label) else context.getString(R.string.problem_key_title))
        }
    }

    private fun post(tag: String, title: String) {
        notifications.createNotificationChannel(
            NotificationChannel(CHANNEL, context.getString(R.string.alert_channel), NotificationManager.IMPORTANCE_DEFAULT),
        )
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val notification = NotificationCompat.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_tile)
            .setContentTitle(title)
            .setContentText(context.getString(R.string.notif_problem))
            .setColor(BRAND_COLOR)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()
        runCatching { notifications.notify(tag, ALERT_ID, notification) }
    }

    private companion object {
        const val CHANNEL = "alerts"
        const val ALERT_ID = 2
        const val PHONE_KEY = "phone-key"
    }
}
