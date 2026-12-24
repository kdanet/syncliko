package com.syncliko.android.core

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.syncliko.transport.DeviceIdentity
import java.math.BigInteger
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.KeyStoreException
import java.security.PrivateKey
import java.security.Signature
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import javax.security.auth.x500.X500Principal

/** Where the phone's key is kept: Android Keystore, or a stand-in for the tests. Everything here may throw. */
interface KeyVault {
    /** Null only if there's no key yet; a key that can't be read throws. */
    fun key(): PrivateKey?
    fun certificate(): X509Certificate?
    fun generate()
    fun delete()
}

/**
 * The phone's TLS identity, read from [vault] when it's first needed and kept from then on. The Mac pins SHA-256 of the
 * certificate, so a new key means pairing again.
 *
 * Keystore can fail for a while (early boot, right after an OTA on some Samsungs), so everything here may throw; the
 * next call tries again.
 */
class KeystoreIdentity(
    private val vault: KeyVault = AndroidKeyVault,
    private val pause: () -> Unit = { Thread.sleep(500) },
) : DeviceIdentity {
    private class Loaded(val key: PrivateKey, val certificate: X509Certificate)
    @Volatile private var loaded: Loaded? = null

    override val privateKey get() = current().key
    override val certificate get() = current().certificate

    val isLoaded: Boolean get() = loaded != null

    fun load() {
        current()
    }

    /**
     * Makes a new key if the current one still can't be used after a few tries. Returns whether it did: every Mac has to
     * be paired again then.
     */
    fun replaceIfBroken(): Boolean {
        repeat(3) { attempt ->
            if (attempt > 0) pause()
            if (runCatching(::reload).isSuccess) return false
        }
        synchronized(this) {
            loaded = null
            vault.delete()
        }
        return true
    }

    @Synchronized private fun current(): Loaded = loaded ?: read().also { loaded = it }

    @Synchronized private fun reload() {
        loaded = null
        current()
    }

    private fun read(): Loaded {
        // Only a key that isn't there is made anew. A failure to read it may pass, and a new key would throw the
        // pairing away.
        if (vault.key() == null) vault.generate()
        val key = vault.key() ?: throw KeyStoreException("no key")
        val certificate = vault.certificate() ?: throw KeyStoreException("no certificate")
        // Keystore hands out a damaged key without a word, and only signing with it fails.
        Signature.getInstance("SHA256withECDSA").run {
            initSign(key)
            update(ByteArray(32))
            sign()
        }
        return Loaded(key, certificate)
    }
}

/** An EC P-256 key that never leaves Android Keystore, with the self-signed certificate Keystore issues for it. */
private object AndroidKeyVault : KeyVault {
    private const val ALIAS = "syncliko-identity"
    private const val PROVIDER = "AndroidKeyStore"

    private val keyStore: KeyStore get() = KeyStore.getInstance(PROVIDER).apply { load(null) }

    override fun key() = keyStore.getKey(ALIAS, null) as PrivateKey?

    override fun certificate() = keyStore.getCertificate(ALIAS) as? X509Certificate

    override fun delete() = keyStore.deleteEntry(ALIAS)

    override fun generate() {
        val now = System.currentTimeMillis()
        val spec = KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
            .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
            // TLS signs with SHA-256; Conscrypt may also request raw (NONE) signing of a precomputed digest.
            .setDigests(KeyProperties.DIGEST_SHA256, KeyProperties.DIGEST_NONE)
            // Without the device name: "Galaxy S24+" isn't valid here ("+" is syntax), and nobody reads it anyway.
            // The Mac pins the hash and learns the name from the hello message.
            .setCertificateSubject(X500Principal("CN=Syncliko Android, O=Syncliko"))
            .setCertificateSerialNumber(BigInteger.valueOf(now))
            .setCertificateNotBefore(Date(now - 86_400_000L))
            .setCertificateNotAfter(Date(now + 86_400_000L * 365 * 20))
            .build()
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, PROVIDER).apply { initialize(spec) }.generateKeyPair()
    }
}
