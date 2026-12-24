package com.syncliko.android.core

import android.content.Context
import android.os.Build
import android.provider.Settings
import java.util.UUID

/** Small persistent settings (SharedPreferences + JSON). */
class Store(context: Context) {
    private val prefs = context.getSharedPreferences("syncliko", Context.MODE_PRIVATE)

    val deviceId: String =
        prefs.getString("deviceId", null) ?: ("android-" + UUID.randomUUID().toString()).also { prefs.edit().putString("deviceId", it).apply() }

    val deviceName: String =
        Settings.Global.getString(context.contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() }
            ?: "${Build.MANUFACTURER.replaceFirstChar { it.uppercase() }} ${Build.MODEL}"

    var macs: List<PairedMac>
        get() = SavedMacs.decode(prefs.getString("macs", null) ?: return migrateMac())
        set(value) = prefs.edit().putString("macs", SavedMacs.encode(value)).apply()

    /** Before 0.5 there was only one Mac, saved on its own. */
    private fun migrateMac(): List<PairedMac> {
        val macs = prefs.getString("mac", null)
            ?.let { SavedMacs.migrate(it, prefs.getLong("handledCopyAt", 0), prefs.getString("usedInvite", null)) }.orEmpty()
        prefs.edit().putString("macs", SavedMacs.encode(macs)).remove("mac").remove("handledCopyAt").remove("usedInvite").apply()
        return macs
    }

    /** The newest [PairedMac.handledCopyAt] of the Macs that were unpaired. */
    var unpairedCopyAt: Long
        get() = prefs.getLong("unpairedCopyAt", 0)
        set(value) = prefs.edit().putLong("unpairedCopyAt", value).apply()

    var syncPaused: Boolean
        get() = prefs.getBoolean("paused", false)
        set(value) = prefs.edit().putBoolean("paused", value).apply()

    var autoCapture: Boolean
        get() = prefs.getBoolean("autoCapture", true)
        set(value) = prefs.edit().putBoolean("autoCapture", value).apply()

    var dynamicColor: Boolean
        get() = prefs.getBoolean("dynamicColor", false)
        set(value) = prefs.edit().putBoolean("dynamicColor", value).apply()

    var autostartAcknowledged: Boolean
        get() = prefs.getBoolean("autostartAck", false)
        set(value) = prefs.edit().putBoolean("autostartAck", value).apply()

    /** Show copies marked as secret as dots in Recent until asked. */
    var hideSecrets: Boolean
        get() = prefs.getBoolean("hideSecrets", true)
        set(value) = prefs.edit().putBoolean("hideSecrets", value).apply()

    /** The user doesn't want notifications; stop asking. */
    var notificationsDeclined: Boolean
        get() = prefs.getBoolean("notificationsDeclined", false)
        set(value) = prefs.edit().putBoolean("notificationsDeclined", value).apply()

    /** The Mac that was sent files last, by its id. It comes first when there's a choice. */
    var lastFileMac: String?
        get() = prefs.getString("lastFileMac", null)
        set(value) = prefs.edit().putString("lastFileMac", value).apply()

    /** The question about notifications that comes with the first files has been asked. */
    var askedForFileNotifications: Boolean
        get() = prefs.getBoolean("askedForFileNotifications", false)
        set(value) = prefs.edit().putBoolean("askedForFileNotifications", value).apply()

    /** The line in Files that offers notifications was put away. */
    var fileNotificationsDeclined: Boolean
        get() = prefs.getBoolean("fileNotificationsDeclined", false)
        set(value) = prefs.edit().putBoolean("fileNotificationsDeclined", value).apply()

    var sendOnOpen: Boolean
        get() = prefs.getBoolean("sendOnOpen", true)
        set(value) = prefs.edit().putBoolean("sendOnOpen", value).apply()
}
