package com.syncliko.android.sync

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.service.quicksettings.TileService
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.lifecycle.LifecycleService
import androidx.lifecycle.lifecycleScope
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.syncliko.android.R
import com.syncliko.android.SynclikoApp
import com.syncliko.android.capture.CaptureEngine
import com.syncliko.android.capture.ClipboardSendActivity
import com.syncliko.android.capture.ClipboardTileService
import com.syncliko.android.files.FileItem
import com.syncliko.android.files.FileNotifications
import com.syncliko.android.files.progressText
import com.syncliko.android.ui.MainActivity
import com.syncliko.protocol.Endpoint
import com.syncliko.transport.SyncClient
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.mapLatest
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.flow.transform
import kotlinx.coroutines.launch
import java.util.concurrent.TimeUnit

/**
 * Foreground service that keeps the connections to the Macs alive, so Mac → phone copies land
 * instantly even when the app is in the background.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class SyncService : LifecycleService() {
    private val controller get() = (application as SynclikoApp).controller

    /** The user swiped the notification away (allowed for FGS on Android 14+): don't keep re-posting it. */
    private var dismissed = false

    private var lastStartId = 0
    private var stopping: Job? = null

    override fun onCreate() {
        super.onCreate()
        createChannel()
        FileNotifications.createChannel(this)
        val files = controller.files.busy.value
        val first = if (files.isEmpty()) {
            buildStatus(model(controller.macs.value, controller.paused.value, controller.phoneKeyBroken.value, controller.capture.status.value))
        } else {
            buildProgress(files)
        }
        if (!startInForeground(first)) {
            stopSelf()
            return
        }
        lifecycleScope.launch { showNotifications() }
        lifecycleScope.launch {
            combine(controller.files.busy, controller.hostedByAccessibility) { files, hosted -> hosted && files.isEmpty() }
                .distinctUntilChanged().collect { stopIfIdle() }
        }
    }

    private suspend fun showNotifications() {
        val status = combine(controller.macs, controller.paused, controller.phoneKeyBroken, controller.capture.status, ::model)
            .distinctUntilChanged()
            // While the screen is off the connection sleeps on purpose; nobody sees the notification.
            .combine(controller.dozing) { model, dozing -> model.takeUnless { dozing } }
            // Reconnects take well under a second: don't flash "Connecting…" for them. Only a state
            // that lasts is worth a notification update (each one wakes SystemUI).
            .mapLatest { model ->
                if (model != null && !model.connected && !model.paused && !model.important) delay(STATE_SETTLE_MS)
                model
            }
            .filterNotNull()
            .distinctUntilChanged()
        val notifications = getSystemService(NotificationManager::class.java)
        var wasMoving = false
        // More updates than this Android would drop. The files that arrive have notifications, too, so after the last one the status
        // waits a moment: it's posted only once, and without it that file would seem to be on its way forever.
        val moving = controller.files.busy.transform {
            if (wasMoving && it.isEmpty()) delay(PROGRESS_MS)
            emit(controller.files.busy.value)
            delay(PROGRESS_MS)
        }
        // The first state may take a while to settle, and a file doesn't wait for it.
        combine(status.onStart<NotificationModel?> { emit(null) }, moving, ::Pair).collect { (model, files) ->
            val isMoving = files.isNotEmpty()
            if (isMoving && !wasMoving) dismissed = false // it was about something else
            wasMoving = isMoving
            when {
                isMoving -> if (!dismissed) notifications.notify(NOTIFICATION_ID, buildProgress(files))
                // Here only for the files, and about to stop.
                controller.accessibilityHosted -> Unit
                model == null || (dismissed && !model.important) -> Unit
                else -> {
                    dismissed = false
                    notifications.notify(NOTIFICATION_ID, buildStatus(model))
                    runCatching { TileService.requestListeningState(this, ComponentName(this, ClipboardTileService::class.java)) }
                }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        lastStartId = startId
        when (intent?.action) {
            ACTION_PAUSE -> controller.setPaused(true)
            ACTION_RESUME -> controller.setPaused(false)
            ACTION_CANCEL_FILES -> controller.files.cancel(intent.getStringArrayExtra(EXTRA_FILES).orEmpty().toList())
            ACTION_DISMISSED -> {
                dismissed = true
                return START_STICKY
            }
        }
        if (controller.active.isEmpty()) {
            stopSelf()
            return START_NOT_STICKY
        }
        controller.startSync()
        stopIfIdle()
        // The accessibility service brings the app back by itself.
        return if (controller.accessibilityHosted) START_NOT_STICKY else START_STICKY
    }

    /**
     * With the accessibility service keeping the process alive, this one and its notification are needed only while files move.
     * The delay is for the next file. One that was cut off gets longer: once stopped, Android may not let us start again from the
     * background when its connection is back.
     */
    private fun stopIfIdle() {
        stopping?.cancel()
        stopping = if (controller.needsService) null else lifecycleScope.launch {
            delay(if (controller.files.log.value.underWay.isEmpty()) IDLE_MS else BROKEN_MS)
            // With the id of the last start: another one that's just on its way here keeps the service running.
            if (!controller.needsService) stopSelf(lastStartId)
        }
    }

    /** Android 15+: called if the system decides the foreground service ran too long. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        Log.w("Syncliko", "foreground service timeout ($fgsType)")
        stopSelf()
    }

    override fun onDestroy() {
        controller.onServiceStopped()
        super.onDestroy()
    }

    private fun startInForeground(notification: Notification): Boolean = try {
        ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        true
    } catch (e: Exception) {
        // ForegroundServiceStartNotAllowedException / missing type prerequisites: don't crash-loop.
        Log.w("Syncliko", "can't run in foreground: ${e.message}")
        false
    }

    private fun createChannel() {
        val channel = NotificationChannel(CHANNEL_ID, getString(R.string.notif_channel), NotificationManager.IMPORTANCE_LOW).apply {
            description = getString(R.string.notif_channel_desc)
            setShowBadge(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
    }

    private fun title(macs: List<MacState>, status: SyncStatus): String {
        fun names(which: MacStatus) = macNames(this, macs.filter { it.status == which }.map { it.label })
        return when (status) {
            SyncStatus.PAUSED -> getString(R.string.notif_paused)
            SyncStatus.PAUSED_ON_MAC -> getString(R.string.status_paused_on_mac, names(MacStatus.PAUSED_THERE))
            SyncStatus.CONNECTED -> {
                val only = macs.singleOrNull { it.status == MacStatus.CONNECTED }?.connection as? SyncClient.State.Connected
                val remote = only?.endpoint?.kind == Endpoint.Kind.TAILSCALE
                getString(if (remote) R.string.notif_connected_tailscale else R.string.notif_connected, names(MacStatus.CONNECTED))
            }
            SyncStatus.CONNECTING -> getString(R.string.notif_connecting, names(MacStatus.CONNECTING))
            else -> getString(R.string.notif_waiting, macNames(this, macs.filter { it.mac.enabled }.map { it.label }))
        }
    }

    private data class NotificationModel(val connected: Boolean, val paused: Boolean, val important: Boolean, val title: String, val text: String?)

    private fun model(macs: List<MacState>, paused: Boolean, keyBroken: Boolean, capture: CaptureEngine.Status): NotificationModel {
        val problem = overallStatus(macs, paused = false, keyBroken) in setOf(SyncStatus.NEEDS_PAIRING, SyncStatus.PHONE_KEY_BROKEN)
        return NotificationModel(
            connected = macs.any { it.isConnected },
            paused = paused,
            important = problem || (capture.proPending && !capture.accessibilityOn),
            title = title(macs, overallStatus(macs, paused, keyBroken)),
            text = when {
                problem -> getString(R.string.notif_problem)
                paused -> null
                capture.proPending && !capture.accessibilityOn -> getString(R.string.notif_pro_pending)
                controller.autoCapture.value && capture.method != CaptureEngine.Method.MANUAL -> getString(R.string.notif_auto_on)
                else -> getString(R.string.notif_auto_off, getString(R.string.action_send_clipboard))
            },
        )
    }

    private fun builder(channel: String) = NotificationCompat.Builder(this, channel)
        .setSmallIcon(R.drawable.ic_tile)
        .setColor(BRAND_COLOR)
        .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        .setDeleteIntent(PendingIntent.getService(this, 3, intent(this).setAction(ACTION_DISMISSED), PendingIntent.FLAG_IMMUTABLE))
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .setSilent(true)
        .setVisibility(NotificationCompat.VISIBILITY_PRIVATE)

    private fun buildStatus(model: NotificationModel): Notification {
        val send = PendingIntent.getActivity(this, 1, ClipboardSendActivity.intent(this), PendingIntent.FLAG_IMMUTABLE)
        val toggle = PendingIntent.getService(
            this,
            2,
            intent(this).setAction(if (model.paused) ACTION_RESUME else ACTION_PAUSE),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return builder(CHANNEL_ID)
            .setContentTitle(model.title)
            .setContentText(model.text)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            // Started for a file so small that it's over already: then there's no need to show anything.
            .setForegroundServiceBehavior(
                if (controller.accessibilityHosted) NotificationCompat.FOREGROUND_SERVICE_DEFERRED else NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE,
            )
            .apply {
                if (model.connected && !model.paused) addAction(R.drawable.ic_tile, getString(R.string.action_send_clipboard), send)
                addAction(R.drawable.ic_tile, getString(if (model.paused) R.string.action_resume else R.string.action_pause), toggle)
            }
            .build()
    }

    /**
     * About the file that's moving, or will be next. If this turns into the status again afterwards, it belongs to that channel from
     * the start: with the status switched off, Android would refuse the change, and leave the file there forever.
     */
    private fun buildProgress(files: List<FileItem>): Notification {
        val file = files.first()
        val more = files.size - 1
        val cancel = PendingIntent.getService(
            this,
            4,
            intent(this).setAction(ACTION_CANCEL_FILES).putExtra(EXTRA_FILES, files.map { it.id }.toTypedArray()),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val progress = progressText(this, file)
        val size = file.size ?: 0
        return builder(if (controller.accessibilityHosted) FileNotifications.CHANNEL else CHANNEL_ID)
            .setContentTitle(getString(if (file.received) R.string.notif_file_receiving else R.string.notif_file_sending, file.name, file.mac))
            .setContentText(if (more == 0) progress else progress + " · " + resources.getQuantityString(R.plurals.notif_files_more, more, more))
            .setProgress(100, if (size > 0) (file.bytes * 100 / size).toInt() else 0, size == 0L)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .addAction(R.drawable.ic_tile, getString(if (more == 0) R.string.action_cancel else R.string.action_cancel_all), cancel)
            .build()
    }

    companion object {
        private const val NOTIFICATION_ID = 1
        private const val ACTION_PAUSE = "com.syncliko.android.PAUSE"
        private const val ACTION_RESUME = "com.syncliko.android.RESUME"
        private const val ACTION_DISMISSED = "com.syncliko.android.NOTIFICATION_DISMISSED"
        private const val ACTION_CANCEL_FILES = "com.syncliko.android.CANCEL_FILES"
        private const val EXTRA_FILES = "files"
        private const val STATE_SETTLE_MS = 2_500L
        private const val PROGRESS_MS = 1_000L
        private const val IDLE_MS = 3_000L
        private const val BROKEN_MS = 30_000L
        const val CHANNEL_ID = "sync"
        fun intent(context: Context) = Intent(context, SyncService::class.java)
    }
}

/** Restarts sync after reboot or app update. */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val controller = (context.applicationContext as SynclikoApp).controller
        if (controller.active.isEmpty()) return
        controller.ensureRunning()
        Watchdog.schedule(context)
    }
}

/**
 * Every 15 minutes, brings the service back if the system or an OEM battery manager killed it.
 * Apps exempt from battery optimization may start a foreground service from the background.
 */
class Watchdog(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {
    override suspend fun doWork(): Result {
        val controller = (applicationContext as SynclikoApp).controller
        controller.ensureRunning()
        // Unpaired or switched off, there's nothing to bring back. Pairing and switching on schedule it anew.
        if (controller.active.isEmpty()) WorkManager.getInstance(applicationContext).cancelUniqueWork(NAME)
        return Result.success()
    }

    companion object {
        private const val NAME = "syncliko-watchdog"

        fun schedule(context: Context) {
            WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequestBuilder<Watchdog>(15, TimeUnit.MINUTES).build(),
            )
        }
    }
}
