package com.syncliko.android.core

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import com.syncliko.network.Identity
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

/** Where a key of this phone is kept: Android Keystore, or a stand-in for the tests. Everything here may throw. */
interface KeyVault {
    /** Null only if there's no key yet; a key that can't be read throws. */
    fun key(): PrivateKey?
    fun certificate(): X509Certificate?
    fun generate()
    fun delete()
}

/**
 * A key by which others know this phone, with its certificate, read from [vault] when it's first needed and kept from then on. A new
 * one means pairing again.
 *
 * Keystore can fail for a while (early boot, right after an OTA on some Samsungs), so everything here may throw; the
 * next call tries again.
 */
abstract class KeystoreKey(private val vault: KeyVault, /** What the key has to sign with. */ private val algorithm: String, private val pause: () -> Unit) {
    private class Loaded(val key: PrivateKey, val certificate: X509Certificate)
    @Volatile private var loaded: Loaded? = null

    val privateKey: PrivateKey get() = current().key
    val certificate: X509Certificate get() = current().certificate

    val isLoaded: Boolean get() = loaded != null

    fun load() {
        current()
    }

    /**
     * Makes a new key if the current one still can't be used after a few tries. Returns whether it did: every device has to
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
        Signature.getInstance(algorithm).run {
            initSign(key)
            update(ByteArray(32))
            sign()
        }
        return Loaded(key, certificate)
    }
}

/** For Macs with Syncliko 0.5 and older, which pin SHA-256 of the certificate: P-256. */
class KeystoreIdentity(
    vault: KeyVault = AndroidKeyVault("syncliko-identity", "secp256r1", KeyProperties.DIGEST_SHA256),
    pause: () -> Unit = { Thread.sleep(500) },
) : KeystoreKey(vault, "SHA256withECDSA", pause), DeviceIdentity

/** For the networks of protocol 2, where SHA-256 of the public key is who this phone is: P-384. It also signs who was added and removed. */
class NetworkIdentity(
    vault: KeyVault = AndroidKeyVault("syncliko-network", "secp384r1", KeyProperties.DIGEST_SHA384),
    pause: () -> Unit = { Thread.sleep(500) },
) : KeystoreKey(vault, "SHA384withECDSA", pause), Identity

/** An EC key that never leaves Android Keystore, with the self-signed certificate Keystore issues for it. */
private class AndroidKeyVault(private val alias: String, private val curve: String, private val digest: String) : KeyVault {
    private val keyStore: KeyStore get() = KeyStore.getInstance(PROVIDER).apply { load(null) }

    override fun key() = keyStore.getKey(alias, null) as PrivateKey?

    override fun certificate() = keyStore.getCertificate(alias) as? X509Certificate

    override fun delete() = keyStore.deleteEntry(alias)

    override fun generate() {
        val now = System.currentTimeMillis()
        val spec = KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN or KeyProperties.PURPOSE_VERIFY)
            .setAlgorithmParameterSpec(ECGenParameterSpec(curve))
            // Conscrypt makes the digest for TLS itself and asks for a raw (NONE) signature of it. The other one is for what we sign.
            .setDigests(digest, KeyProperties.DIGEST_NONE)
            // Without the device name: "Galaxy S24+" isn't valid here ("+" is syntax), and nobody reads it anyway.
            // The others go by the hash and learn the name from the hello message.
            .setCertificateSubject(X500Principal("CN=Syncliko Android, O=Syncliko"))
            .setCertificateSerialNumber(BigInteger.valueOf(now))
            .setCertificateNotBefore(Date(now - 86_400_000L))
            .setCertificateNotAfter(Date(now + 86_400_000L * 365 * 20))
            .build()
        KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, PROVIDER).apply { initialize(spec) }.generateKeyPair()
    }

    private companion object {
        const val PROVIDER = "AndroidKeyStore"
    }
}
