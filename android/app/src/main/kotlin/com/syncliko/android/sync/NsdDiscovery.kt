package com.syncliko.android.sync

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.util.Log
import androidx.annotation.RequiresApi
import com.syncliko.network.Protocol
import com.syncliko.protocol.Endpoint
import com.syncliko.protocol.SynclikoProtocol
import com.syncliko.transport.HostPort
import java.net.Inet4Address
import java.net.InetAddress
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Finds paired Macs via Bonjour (`_syncliko._tcp`) and remembers their latest addresses, and for the node all that announces itself
 * for a network (`_syncliko-net._tcp`). Runs only while one is missing to save battery.
 */
class NsdDiscovery(
    context: Context,
    /** Whether a Mac with this id is one of ours. */
    private val isWanted: (String) -> Boolean,
    private val onFound: (macId: String) -> Unit,
    /** Whose it is, the node finds out: only members of a network can tell from the tags. */
    private val onNetwork: (instance: String, tags: String, hosts: List<String>, port: Int) -> Unit,
) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val executor = Executors.newSingleThreadExecutor()
    /** By the type of service. */
    private val listeners = mutableMapOf<String, NsdManager.DiscoveryListener>()
    /** Android 14+: a service is watched until its address arrives. */
    private val callbacks = mutableSetOf<NsdManager.ServiceInfoCallback>()
    /** Before Android 14 only one service can be resolved at a time; the rest wait here. */
    private val queue = ArrayDeque<Pair<String, NsdServiceInfo>>()
    private var resolving = false

    private val addresses = ConcurrentHashMap<String, HostPort>()

    fun address(macId: String): HostPort? = addresses[macId]

    /** Looks for these and stops looking for anything else. */
    @Synchronized
    fun search(macs: Boolean, networks: Boolean) {
        val wanted = listOfNotNull(SynclikoProtocol.BONJOUR_TYPE.takeIf { macs }, Protocol.SERVICE.takeIf { networks })
        (listeners.keys - wanted.toSet()).forEach(::stop)
        wanted.forEach(::start)
    }

    private fun start(type: String) {
        if (type in listeners) return
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) = Unit
            override fun onDiscoveryStopped(serviceType: String) = Unit
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                Log.w(TAG, "discovery of $type failed: $errorCode")
                synchronized(this@NsdDiscovery) { listeners.remove(type, this) }
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) = Unit
            override fun onServiceFound(info: NsdServiceInfo) = resolve(type, info)
            override fun onServiceLost(info: NsdServiceInfo) = Unit
        }
        listeners[type] = l
        runCatching { nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, l) }
            .onFailure { listeners.remove(type) }
    }

    private fun stop(type: String) {
        listeners.remove(type)?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        queue.removeAll { it.first == type }
        if (listeners.isEmpty() && Build.VERSION.SDK_INT >= 34) {
            callbacks.forEach { runCatching { nsd.unregisterServiceInfoCallback(it) } }
            callbacks.clear()
        }
    }

    fun forget(macId: String) {
        addresses.remove(macId)
    }

    /** Another Mac has this address now. */
    fun forget(macId: String, address: HostPort) {
        addresses.computeIfPresent(macId) { _, known -> known.takeUnless { it.host == address.host && it.port == address.port } }
    }

    @Synchronized
    private fun resolve(type: String, info: NsdServiceInfo) {
        if (type !in listeners) return
        if (Build.VERSION.SDK_INT >= 34) {
            watch(type, info)
        } else {
            queue.addLast(type to info)
            resolveNext()
        }
    }

    @RequiresApi(34)
    private fun watch(type: String, info: NsdServiceInfo) {
        val callback = object : NsdManager.ServiceInfoCallback {
            override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) = done(this)
            override fun onServiceUpdated(resolved: NsdServiceInfo) {
                accept(type, resolved)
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
        val (type, info) = queue.removeFirstOrNull() ?: return
        resolving = true
        val finished = {
            synchronized(this) { resolving = false }
            resolveNext()
        }
        runCatching {
            nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = finished()
                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    accept(type, resolved)
                    finished()
                }
            })
        }.onFailure { synchronized(this) { resolving = false } }
    }

    private fun accept(type: String, info: NsdServiceInfo) {
        if (type == Protocol.SERVICE) {
            val tags = info.attributes["t"]?.decodeToString() ?: return
            return onNetwork(info.serviceName, tags, addresses(info).mapNotNull { it.hostAddress }, info.port)
        }
        val id = info.attributes["id"]?.decodeToString() ?: return
        if (!isWanted(id)) return
        val address = addresses(info).firstOrNull() ?: return
        val found = HostPort(address.hostAddress ?: return, info.port, Endpoint.Kind.BONJOUR)
        if (addresses.put(id, found) != found) Log.i(TAG, "found $id at $found")
        // Also at the address we knew: the Mac just announced itself, so it's back.
        onFound(id)
    }

    /** IPv4 first. */
    private fun addresses(info: NsdServiceInfo): List<InetAddress> =
        (if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(@Suppress("DEPRECATION") info.host)).sortedBy { it !is Inet4Address }

    private companion object {
        const val TAG = "SynclikoNsd"
    }
}
