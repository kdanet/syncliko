package com.syncliko.android.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.transport.HostPort
import java.net.Inet4Address
import java.util.concurrent.Executors

/**
 * Finds the paired Mac via Bonjour (`_syncliko._tcp`) and remembers its latest address.
 * Runs only while disconnected to save battery.
 */
class NsdDiscovery(context: Context, private val macDeviceId: () -> String?) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val executor = Executors.newSingleThreadExecutor()
    private var listener: NsdManager.DiscoveryListener? = null
    /** Android 14+: a service is watched until its address arrives. */
    private val callbacks = mutableSetOf<NsdManager.ServiceInfoCallback>()
    /** Before Android 14 only one service can be resolved at a time; the rest wait here. */
    private val queue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    @Volatile var latest: HostPort? = null
        private set

    var onFound: (() -> Unit)? = null

    @Synchronized
    fun start() {
        if (listener != null) return
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "discovery failed: $errorCode")
                synchronized(this@NsdDiscovery) { if (listener === this) listener = null }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onServiceFound(info: NsdServiceInfo) = resolve(info)
            override fun onServiceLost(info: NsdServiceInfo) = Unit
        }
        listener = l
        runCatching { nsd.discoverServices(SynclikoProtocol.BONJOUR_TYPE, NsdManager.PROTOCOL_DNS_SD, l) }
            .onFailure { listener = null }
    }

    @Synchronized
    fun stop() {
        listener?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        listener = null
        queue.clear()
        if (Build.VERSION.SDK_INT >= 34) {
            callbacks.forEach { runCatching { nsd.unregisterServiceInfoCallback(it) } }
            callbacks.clear()
        }
    }

    /** The paired Mac changed: the address found belongs to the old one. */
    fun forget() {
        latest = null
    }

    @Synchronized
    private fun resolve(info: NsdServiceInfo) {
        if (listener == null) return
        if (Build.VERSION.SDK_INT >= 34) {
            watch(info)
        } else {
            queue.addLast(info)
            resolveNext()
        }
    }

    @RequiresApi(34)
    private fun watch(info: NsdServiceInfo) {
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = done(this)
            override fun onServiceUpdated(resolved: NsdServiceInfo) {
                accept(resolved)
                done(this)
                runCatching { nsd.unregisterServiceInfoCallback(this) }
            }
            override fun onServiceLost() = Unit
            override fun onServiceInfoCallbackUnregistered() = Unit
        }
        callbacks += callback
        runCatching { nsd.registerServiceInfoCallback(info, executor, callback) }.onFailure { done(callback) }
    }

    @RequiresApi(34)
    @Synchronized
    private fun done(callback: NsdManager.ServiceInfoCallback) {
        callbacks -= callback
    }

    @Suppress("DEPRECATION")
    @Synchronized
    private fun resolveNext() {
        if (resolving) return
        val info = queue.removeFirstOrNull() ?: return
        resolving = true
        val finished = {
            synchronized(this) { resolving = false }
            resolveNext()
        }
        runCatching {
            nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = finished()
                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    accept(resolved)
                    finished()
                }
            })
        }.onFailure { synchronized(this) { resolving = false } }
    }

    private fun accept(info: NsdServiceInfo) {
        val id = info.attributes["id"]?.decodeToString()
        if (id == null || id != macDeviceId()) return
        val address = if (Build.VERSION.SDK_INT >= 34) {
            info.hostAddresses.firstOrNull { it is Inet4Address } ?: info.hostAddresses.firstOrNull()
        } else {
            @Suppress("DEPRECATION") info.host
        } ?: return
        val found = HostPort(address.hostAddress ?: return, info.port, Endpoint.Kind.BONJOUR)
        if (found != latest) Log.i(TAG, "found Mac at $found")
        latest = found
        // Also at the address we knew: the Mac just announced itself, so it's back.
        onFound?.invoke()
    }

    private companion object {
        const val TAG = "SynclikoNsd"
    }
}
