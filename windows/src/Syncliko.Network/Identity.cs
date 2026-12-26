using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Syncliko.Network;

/// <summary>The key a device uses for TLS and for signing statements. It is what the others know the device by.</summary>
public interface IIdentity : IDisposable
{
    /// <summary>The public key as SubjectPublicKeyInfo.</summary>
    byte[] Spki { get; }
    Key Key { get; }

    /// <summary>A self-signed certificate with a private key that TLS can use. On Windows that means one kept in a key store under a name: the
    /// system does the handshake in another process, which can't see keys that exist in our memory only.</summary>
    X509Certificate2 Certificate { get; }

    /// <summary>ECDSA with SHA-384, DER-encoded.</summary>
    byte[] Sign(byte[] message);
}

static class Certificates
{
    /// <summary>With a neutral name and neutral dates: anybody who connects can read it.</summary>
    public static X509Certificate2 Make(ECDsa key)
    {
        var name = new X500DistinguishedName("CN=Syncliko");
        var r = new CertificateRequest(name, key, HashAlgorithmName.SHA384);
        r.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature, critical: true));
        r.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension([new Oid("1.3.6.1.5.5.7.3.1"), new Oid("1.3.6.1.5.5.7.3.2")], critical: false)); // server, client
        var serial = Crypto.Random(16);
        serial[0] = (byte)(serial[0] & 0x7f | 0x40); // positive, and never begins with a zero
        return r.Create(name, X509SignatureGenerator.CreateForECDsa(key), new DateTimeOffset(2026, 1, 1, 0, 0, 0, TimeSpan.Zero), new DateTimeOffset(2076, 1, 1, 0, 0, 0, TimeSpan.Zero), serial);
    }
}

/// <summary>A P-384 key in Windows' own key store. It can't be exported, so whoever copies the files of this user still isn't this device.
/// Not in the TPM: clearing that would lose all pairings.</summary>
[SupportedOSPlatform("windows")]
public sealed class CngIdentity : IIdentity
{
    readonly CngKey _key;
    readonly ECDsaCng _signer;

    CngIdentity(CngKey key)
    {
        _key = key;
        _signer = new ECDsaCng(key);
        Spki = _signer.ExportSubjectPublicKeyInfo();
        Key = Key.OfSpki(Spki);
        using var bare = Certificates.Make(_signer);
        // Links the certificate to the key by the key's name; nothing is exported.
        Certificate = bare.CopyWithPrivateKey(_signer);
    }

    public byte[] Spki { get; }
    public Key Key { get; }
    public X509Certificate2 Certificate { get; }
    public byte[] Sign(byte[] message) => _signer.SignData(message, HashAlgorithmName.SHA384, DSASignatureFormat.Rfc3279DerSequence);

    /// <summary>Opens the key of that name, or makes it. One that is there but can't be opened is an error: a new one would mean pairing
    /// everything again.</summary>
    public static CngIdentity Open(string name = "Syncliko device")
    {
        var provider = CngProvider.MicrosoftSoftwareKeyStorageProvider;
        return new CngIdentity(CngKey.Exists(name, provider)
            ? CngKey.Open(name, provider)
            : CngKey.Create(CngAlgorithm.ECDsaP384, name, new CngKeyCreationParameters { Provider = provider, ExportPolicy = CngExportPolicies.None, KeyUsage = CngKeyUsages.Signing }));
    }

    /// <summary>For uninstalling with everything.</summary>
    public static void Delete(string name = "Syncliko device")
    {
        var provider = CngProvider.MicrosoftSoftwareKeyStorageProvider;
        if (CngKey.Exists(name, provider)) CngKey.Open(name, provider).Delete();
    }

    public void Dispose() { Certificate.Dispose(); _signer.Dispose(); _key.Dispose(); }
}

/// <summary>A key in a file only its owner can read, in the format of the Linux version. For tests and systems without a key store.</summary>
public sealed class FileIdentity : IIdentity
{
    readonly ECDsa _signer;

    FileIdentity(byte[] pkcs8, byte[]? certificate)
    {
        _signer = ECDsa.Create();
        _signer.ImportPkcs8PrivateKey(pkcs8, out _);
        Spki = _signer.ExportSubjectPublicKeyInfo();
        Key = Key.OfSpki(Spki);
        using var bare = certificate is null ? Certificates.Make(_signer) : X509CertificateLoader.LoadCertificate(certificate);
        using var whole = bare.CopyWithPrivateKey(_signer);
        // Windows' TLS can't use the key in memory that this gives; on the way through PKCS #12 it lands in the key store.
        Certificate = OperatingSystem.IsWindows() ? X509CertificateLoader.LoadPkcs12(whole.Export(X509ContentType.Pkcs12), null) : new X509Certificate2(whole);
    }

    public byte[] Spki { get; }
    public Key Key { get; }
    public X509Certificate2 Certificate { get; }
    public byte[] Sign(byte[] message) => _signer.SignData(message, HashAlgorithmName.SHA384, DSASignatureFormat.Rfc3279DerSequence);

    /// <summary>A key for this run only.</summary>
    public static FileIdentity Temporary()
    {
        using var key = ECDsa.Create(ECCurve.NamedCurves.nistP384);
        return new FileIdentity(key.ExportPkcs8PrivateKey(), null);
    }

    /// <summary>Opens identity.json, or makes it. A key that came from another machine, with a copied home directory, is replaced: two devices
    /// with one key would throw each other out for ever. The networks go with it, see <see cref="Store"/>.</summary>
    public static FileIdentity Open(string folder)
    {
        PrivateFile.MakeFolder(folder);
        var path = Path.Combine(folder, "identity.json");
        var machine = MachineId() is { } id ? Crypto.Sha256("syncliko-machine"u8.ToArray(), System.Text.Encoding.UTF8.GetBytes(id)).ToString() : null;
        if (File.Exists(path))
        {
            // A damaged key is reported, not replaced: a new one means pairing everything again.
            SavedIdentity? saved;
            try { saved = JsonSerializer.Deserialize(File.ReadAllBytes(path), StoreJson.Default.SavedIdentity); }
            catch (JsonException) { throw Damaged(); }
            if (saved is null) throw Damaged();
            if (saved.Machine is null || machine is null || saved.Machine == machine)
            {
                try { return new FileIdentity(Crypto.Unb64(saved.Key) ?? throw Damaged(), Crypto.Unb64(saved.Certificate) ?? throw Damaged()); }
                catch (CryptographicException) { throw Damaged(); }
            }
        }
        var made = Temporary();
        PrivateFile.Write(path, JsonSerializer.SerializeToUtf8Bytes(
            new SavedIdentity { Key = Crypto.B64(made._signer.ExportPkcs8PrivateKey()), Certificate = Crypto.B64(made.Certificate.RawData), Machine = machine }, StoreJson.Default.SavedIdentity));
        return made;
    }

    static InvalidDataException Damaged() => new("identity.json is damaged");

    static string? MachineId()
    {
        foreach (var path in new[] { "/etc/machine-id", "/var/lib/dbus/machine-id" })
            if (File.Exists(path) && File.ReadAllText(path).Trim() is { Length: > 0 } id) return id;
        return null;
    }

    public void Dispose() { Certificate.Dispose(); _signer.Dispose(); }
}

sealed record SavedIdentity
{
    public required string Key { get; init; }
    public required string Certificate { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public string? Machine { get; init; }
}
