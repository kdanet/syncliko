package com.syncliko.android.core

import android.content.Context
import android.os.Build
import android.provider.Settings
import com.syncliko.network.Storage
import java.io.File
import java.io.IOException
import java.util.UUID

/** Small persistent settings (SharedPreferences + JSON). */
class Store(context: Context) : NetworkMemory {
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

    /** What the node remembers of its networks. Not among the settings: it changes with every copy and has to be on the disk at once. */
    val network = StateFile(File(context.filesDir, "network.json"))

    override var devices: List<NetDevice>
        get() = NetDevice.decode(prefs.getString("netDevices", null).orEmpty())
        set(value) = prefs.edit().putString("netDevices", NetDevice.encode(value)).apply()

    override var ownKey: String?
        get() = prefs.getString("netKey", null)
        set(value) = prefs.edit().putString("netKey", value).apply()

    override var copyAt: Long
        get() = prefs.getLong("netCopyAt", 0)
        set(value) = prefs.edit().putLong("netCopyAt", value).apply()

    /** The pairing link of protocol 2 used last. Used once, it's no secret any more. */
    var usedInvite: String?
        get() = prefs.getString("netInvite", null)
        set(value) = prefs.edit().putString("netInvite", value).apply()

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

    /** The device that was sent files last, by its id. It comes first when there's a choice. */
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

/** One text in one file, replaced as a whole or not at all, also if the battery is taken out in the middle. */
class StateFile(private val file: File) : Storage {
    override fun load(): String? = if (file.exists()) file.readText() else null

    override fun save(state: String) {
        val next = File(file.path + ".tmp")
        next.outputStream().use {
            it.write(state.encodeToByteArray())
            it.fd.sync()
        }
        if (!next.renameTo(file)) throw IOException("can't replace ${file.name}")
    }

    /** It can't be read and never will be. Kept for whoever wants to know why. */
    fun setAside() {
        file.renameTo(File(file.path + ".broken"))
    }
}
