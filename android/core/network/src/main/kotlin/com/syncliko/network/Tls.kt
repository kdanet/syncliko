package com.syncliko.network

import java.io.IOException
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.security.Principal
import java.security.SecureRandom
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.SSLParameters
import javax.net.ssl.SSLSocket
import javax.net.ssl.X509ExtendedKeyManager
import javax.net.ssl.X509ExtendedTrustManager

/** An open connection and who is at the other end. */
internal class Secured(val tls: SSLSocket, private val tcp: Socket, val spki: ByteArray) {
    val peer = Id.ofKey(spki)
    val isOverlay = isOverlay(tls.inetAddress)

    /** Never waits. Closing the TLS socket may, while another thread is stuck in it. */
    fun abort() { runCatching { tcp.close() } }
}

/** TLS 1.3 with a key of our own on both sides. The key is all that counts: no authorities, names or dates (§1). */
internal object Tls {
    private const val ALIAS = "syncliko"

    /** A new one for every connection: with a session of its own none can be resumed, and a resumed one skips the certificate. */
    fun context(identity: Identity, expected: Id?): SSLContext {
        val keyManager = object : X509ExtendedKeyManager() {
            override fun getClientAliases(keyType: String?, issuers: Array<out Principal>?) = arrayOf(ALIAS)
            override fun chooseClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, socket: Socket?) = ALIAS
            override fun chooseEngineClientAlias(keyType: Array<out String>?, issuers: Array<out Principal>?, engine: SSLEngine?) = ALIAS
            override fun getServerAliases(keyType: String?, issuers: Array<out Principal>?) = arrayOf(ALIAS)
            override fun chooseServerAlias(keyType: String?, issuers: Array<out Principal>?, socket: Socket?) = ALIAS
            override fun chooseEngineServerAlias(keyType: String?, issuers: Array<out Principal>?, engine: SSLEngine?) = ALIAS
            override fun getCertificateChain(alias: String?) = arrayOf(identity.certificate)
            override fun getPrivateKey(alias: String?) = identity.privateKey
        }
        // TLS itself checks that the peer holds the key it shows. Here it has to be the one we expect; whether it is trusted is
        // decided afterwards, from the statements.
        val trustManager = object : X509ExtendedTrustManager() {
            private fun check(chain: Array<out X509Certificate>?) {
                val leaf = chain?.firstOrNull() ?: throw CertificateException("no certificate")
                val key = try { Id.ofKey(spkiOf(leaf)) } catch (e: IllegalArgumentException) { throw CertificateException("unreadable certificate", e) }
                if (expected != null && key != expected) throw CertificateException("another device answered")
            }
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) = check(chain)
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) = check(chain)
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = check(chain)
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, socket: Socket?) = check(chain)
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = check(chain)
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?, engine: SSLEngine?) = check(chain)
            override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
        }
        return SSLContext.getInstance("TLSv1.3").apply { init(arrayOf(keyManager), arrayOf(trustManager), SecureRandom()) }
    }

    fun parameters(from: SSLParameters): SSLParameters = from.apply {
        protocols = arrayOf("TLSv1.3")
        applicationProtocols = arrayOf(Protocol.ALPN)
        // X25519 and P-256 come last: they are under the same suspicion as P-256 keys. Newer than the API we compile against,
        // and without it the system's own order has to do.
        val setGroups = runCatching { SSLParameters::class.java.getMethod("setNamedGroups", Array<String>::class.java) }.getOrNull()
        runCatching { setGroups?.invoke(this, arrayOf("X25519MLKEM768", "secp384r1", "x25519", "secp256r1")) }
    }

    /** Opens TCP on [tcp], then TLS. Blocking; closing [tcp] ends it. [expected] null: whoever answers. */
    fun connect(identity: Identity, tcp: Socket, host: String, port: Int, expected: Id?): Secured {
        try {
            tcp.tcpNoDelay = true
            tcp.keepAlive = true
            tcp.connect(InetSocketAddress(host, port), 5_000)
            tcp.soTimeout = 8_000
            // Not the real host: Java would send its name in the clear (SNI).
            val tls = context(identity, expected).socketFactory.createSocket(tcp, "syncliko", port, true) as SSLSocket
            tls.sslParameters = parameters(tls.sslParameters)
            tls.startHandshake()
            return secured(tls, tcp)
        } catch (e: Exception) {
            runCatching { tcp.close() }
            throw e
        }
    }

    /** After the handshake, on either side. */
    fun secured(tls: SSLSocket, tcp: Socket): Secured {
        if (tls.applicationProtocol != Protocol.ALPN) throw IOException("not Syncliko")
        tcp.soTimeout = 0 // from here on [Node] notices when it falls silent
        return Secured(tls, tcp, spkiOf(tls.session.peerCertificates.first() as X509Certificate))
    }
}

/** An address of Tailscale, NetBird, WireGuard and the like. */
internal fun isOverlay(address: InetAddress?): Boolean {
    val b = address?.address ?: return false
    return if (address is Inet6Address) b[0].toInt() and 0xfe == 0xfc else b[0].toInt() == 100 && b[1].toInt() and 0xc0 == 64
}

/**
 * Only looks at the text. Not InetAddress.getByName: it asks the DNS about anything that is almost an address, such as 999.1.1.1,
 * and the node would wait for that. Others tell us these.
 */
internal fun endpoint(host: String, port: Int): Endpoint {
    val v4 = host.split('.').map { it.toIntOrNull() ?: -1 }
    val isOverlay = when {
        ':' in host -> (host.substringBefore(':').toIntOrNull(16) ?: 0) and 0xfe00 == 0xfc00
        v4.size == 4 && -1 !in v4 && v4[0] == 100 -> v4[1] in 64..127
        else -> host.endsWith(".ts.net")
    }
    return Endpoint(host, if (isOverlay) "overlay" else "lan", port)
}
