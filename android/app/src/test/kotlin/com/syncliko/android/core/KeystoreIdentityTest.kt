package com.syncliko.android.core

import java.math.BigInteger
import java.security.InvalidKeyException
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.PrivateKey
import java.security.UnrecoverableKeyException
import java.security.cert.X509Certificate
import java.security.spec.ECGenParameterSpec
import java.util.Date
import org.bouncycastle.asn1.x500.X500Name
import org.bouncycastle.cert.jcajce.JcaX509CertificateConverter
import org.bouncycastle.cert.jcajce.JcaX509v3CertificateBuilder
import org.bouncycastle.operator.jcajce.JcaContentSignerBuilder
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class KeystoreIdentityTest {
    /** Android Keystore as it behaves on a bad day. */
    private class FakeVault(private val curve: String = "secp256r1", private val algorithm: String = "SHA256withECDSA") : KeyVault {
        var pair: KeyPair? = null
        var made = 0
        /** How many more reads of the key fail. */
        var failingReads = 0
        var certificateLost = false
        /** The key is handed out as usual, but signing with it fails. */
        var damaged = false
        private var issued: X509Certificate? = null

        override fun key(): PrivateKey? {
            if (failingReads > 0) {
                failingReads--
                throw UnrecoverableKeyException("Failed to obtain information about key")
            }
            return if (damaged) DamagedKey else pair?.private
        }

        override fun certificate() = issued.takeUnless { certificateLost }

        override fun generate() {
            made++
            val made = KeyPairGenerator.getInstance("EC").apply { initialize(ECGenParameterSpec(curve)) }.generateKeyPair()
            val name = X500Name("CN=Test")
            val now = System.currentTimeMillis()
            val holder = JcaX509v3CertificateBuilder(name, BigInteger.valueOf(now), Date(now), Date(now + 86_400_000L), name, made.public)
                .build(JcaContentSignerBuilder(algorithm).build(made.private))
            issued = JcaX509CertificateConverter().getCertificate(holder)
            pair = made
        }

        override fun delete() {
            pair = null
            issued = null
            certificateLost = false
            damaged = false
        }
    }

    private object DamagedKey : PrivateKey {
        private fun readResolve(): Any = DamagedKey
        override fun getAlgorithm() = "EC"
        override fun getFormat(): String? = null
        override fun getEncoded(): ByteArray? = null
    }

    private val vault = FakeVault()
    private var pauses = 0
    private fun identity() = KeystoreIdentity(vault) { pauses++ }

    /** A phone that has been paired: its key exists and the app has just been started again. */
    private fun pairedPhone(): ByteArray = identity().fingerprint

    @Test
    fun theKeyIsMadeOnceAndKept() {
        val identity = identity()
        assertFalse(identity.isLoaded)
        val first = identity.fingerprint
        assertTrue(identity.isLoaded)
        assertArrayEquals(first, identity.fingerprint)
        assertArrayEquals("after a restart", first, identity().fingerprint)
        assertEquals(1, vault.made)
    }

    @Test
    fun aFailureThatPassesKeepsThePairing() {
        val paired = pairedPhone()
        val identity = identity()
        vault.failingReads = 1
        assertThrows(UnrecoverableKeyException::class.java) { identity.load() }
        assertFalse(identity.isLoaded)
        assertArrayEquals(paired, identity.fingerprint)
        assertEquals(1, vault.made)
    }

    @Test
    fun aBrokenKeyIsNeverReplacedOnItsOwn() {
        val paired = pairedPhone()
        val identity = identity()
        vault.damaged = true
        repeat(5) { assertThrows(InvalidKeyException::class.java) { identity.load() } }
        vault.damaged = false
        vault.certificateLost = true
        repeat(5) { assertThrows(java.security.KeyStoreException::class.java) { identity.load() } }
        vault.certificateLost = false
        assertArrayEquals(paired, identity.fingerprint)
        assertEquals(1, vault.made)
    }

    @Test
    fun pairingKeepsAKeyThatWorks() {
        val paired = pairedPhone()
        val identity = identity()
        assertFalse(identity.replaceIfBroken())
        assertArrayEquals(paired, identity.fingerprint)
        assertEquals(0, pauses)
    }

    @Test
    fun pairingWaitsForAKeyThatRecovers() {
        val paired = pairedPhone()
        val identity = identity()
        vault.failingReads = 2
        assertFalse(identity.replaceIfBroken())
        assertArrayEquals(paired, identity.fingerprint)
        assertEquals(2, pauses)
        assertEquals(1, vault.made)
    }

    @Test
    fun pairingReplacesAKeyThatCannotBeRead() = replaces { vault.failingReads = 3 }

    @Test
    fun pairingReplacesAKeyThatCannotSign() = replaces { vault.damaged = true }

    @Test
    fun pairingReplacesAKeyWithoutACertificate() = replaces { vault.certificateLost = true }

    /** Also when the key was fine at first and is remembered: the same object, given to the client, moves to the new one. */
    private fun replaces(breakIt: () -> Unit) {
        val identity = identity()
        val old = identity.fingerprint
        breakIt()
        assertTrue(identity.replaceIfBroken())
        assertFalse(old.contentEquals(identity.fingerprint))
        assertEquals(vault.pair?.private, identity.privateKey)
        assertArrayEquals("after a restart", identity.fingerprint, identity().fingerprint)
        assertEquals(2, vault.made)
    }

    /** The key for networks gets the same care. It signs who was added and removed, so it has to be able to. */
    @Test
    fun theKeyForNetworks() {
        val vault = FakeVault("secp384r1", "SHA384withECDSA")
        fun identity() = NetworkIdentity(vault) { pauses++ }
        val identity = identity()
        val key = identity.key
        assertEquals("P-384 as SubjectPublicKeyInfo", 120, identity.spki.size)
        assertEquals("after a restart", key, identity().key)
        val signature = identity.sign("added".encodeToByteArray())
        assertTrue(java.security.Signature.getInstance("SHA384withECDSA").run {
            initVerify(identity.certificate)
            update("added".encodeToByteArray())
            verify(signature)
        })
        vault.damaged = true
        assertThrows(InvalidKeyException::class.java) { identity().load() }
        assertTrue(identity.replaceIfBroken())
        assertFalse("another device to all others", key == identity.key)
        assertEquals(2, vault.made)
    }
}
