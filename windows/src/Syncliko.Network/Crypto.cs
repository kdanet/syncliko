using System.Buffers.Binary;
using System.Buffers.Text;
using System.Formats.Asn1;
using System.Security.Cryptography;

namespace Syncliko.Network;

/// <summary>32 bytes: an id, a network, a nonce. Ordered by its raw bytes, written as base64url.</summary>
public readonly struct Hash : IEquatable<Hash>, IComparable<Hash>
{
    public const int Size = 32;
    readonly ulong _a, _b, _c, _d;

    public Hash(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length != Size) throw new ArgumentException("not 32 bytes", nameof(bytes));
        // Big-endian, so that comparing numbers compares bytes.
        _a = BinaryPrimitives.ReadUInt64BigEndian(bytes);
        _b = BinaryPrimitives.ReadUInt64BigEndian(bytes[8..]);
        _c = BinaryPrimitives.ReadUInt64BigEndian(bytes[16..]);
        _d = BinaryPrimitives.ReadUInt64BigEndian(bytes[24..]);
    }

    public byte[] ToBytes()
    {
        var bytes = new byte[Size];
        BinaryPrimitives.WriteUInt64BigEndian(bytes, _a);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(8), _b);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(16), _c);
        BinaryPrimitives.WriteUInt64BigEndian(bytes.AsSpan(24), _d);
        return bytes;
    }

    public static Hash? Parse(string? text) => Crypto.Unb64(text) is { Length: Size } b ? new Hash(b) : null;
    public static Hash Random() => new(RandomNumberGenerator.GetBytes(Size));

    public override string ToString() => Crypto.B64(ToBytes());
    public bool Equals(Hash o) => _a == o._a && _b == o._b && _c == o._c && _d == o._d;
    public override bool Equals(object? o) => o is Hash h && Equals(h);
    public override int GetHashCode() => HashCode.Combine(_a, _b, _c, _d);
    public static bool operator ==(Hash x, Hash y) => x.Equals(y);
    public static bool operator !=(Hash x, Hash y) => !x.Equals(y);

    public int CompareTo(Hash o) =>
        _a != o._a ? _a.CompareTo(o._a) : _b != o._b ? _b.CompareTo(o._b) : _c != o._c ? _c.CompareTo(o._c) : _d.CompareTo(o._d);
}

/// <summary>A device: SHA-256 of the public key (SubjectPublicKeyInfo) it uses for TLS.</summary>
public readonly record struct Key(Hash Hash) : IComparable<Key>
{
    public static Key OfSpki(ReadOnlySpan<byte> spki) => new(Crypto.Sha256(spki));
    public static Key? Parse(string? text) => Hash.Parse(text) is { } h ? new Key(h) : null;

    /// <summary>The first eight characters, for lists in clip headers.</summary>
    public string Short => ToString()[..8];

    public byte[] ToBytes() => Hash.ToBytes();
    public int CompareTo(Key o) => Hash.CompareTo(o.Hash);
    public override string ToString() => Hash.ToString();
}

public static class Crypto
{
    public static string B64(ReadOnlySpan<byte> bytes) => Base64Url.EncodeToString(bytes);

    /// <summary>Null if this isn't exactly what <see cref="B64"/> writes. .NET would also take padding, spaces and stray bits, and then
    /// devices would disagree about which statements are valid.</summary>
    public static byte[]? Unb64(string? text)
    {
        if (text is null) return null;
        try
        {
            var bytes = Base64Url.DecodeFromChars(text);
            return B64(bytes) == text ? bytes : null;
        }
        catch (FormatException) { return null; }
    }

    public static Hash Sha256(ReadOnlySpan<byte> bytes)
    {
        Span<byte> hash = stackalloc byte[Hash.Size];
        SHA256.HashData(bytes, hash);
        return new Hash(hash);
    }

    public static Hash Sha256(params ReadOnlySpan<byte[]> parts)
    {
        using var h = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        foreach (var p in parts) h.AppendData(p);
        return new Hash(h.GetHashAndReset());
    }

    public static Hash Hmac256(byte[] key, params ReadOnlySpan<byte[]> parts)
    {
        using var h = IncrementalHash.CreateHMAC(HashAlgorithmName.SHA256, key);
        foreach (var p in parts) h.AppendData(p);
        return new Hash(h.GetHashAndReset());
    }

    /// <summary>Constant-time, for secrets.</summary>
    public static bool Same(ReadOnlySpan<byte> a, ReadOnlySpan<byte> b) => CryptographicOperations.FixedTimeEquals(a, b);

    public static byte[] Random(int count) => RandomNumberGenerator.GetBytes(count);

    /// <summary>What precedes the point in the SubjectPublicKeyInfo of a P-384 key.</summary>
    static ReadOnlySpan<byte> P384 =>
        [0x30, 0x76, 0x30, 0x10, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x05, 0x2b, 0x81, 0x04, 0x00, 0x22, 0x03, 0x62, 0x00];

    const int Coordinate = 48;

    /// <summary>Checks a DER signature. The kind of key is read from the SPKI; one this version doesn't know verifies nothing.</summary>
    public static bool Verify(ReadOnlySpan<byte> spki, ReadOnlySpan<byte> message, ReadOnlySpan<byte> signature)
    {
        if (!spki.StartsWith(P384)) return false;
        var point = spki[P384.Length..];
        if (point.Length != 1 + 2 * Coordinate || point[0] != 4) return false;
        // Read here and not by the system, since the systems differ in how much sloppiness they take.
        if (Plain(signature) is not { } plain) return false;
        try
        {
            using var key = ECDsa.Create(new ECParameters
            {
                Curve = ECCurve.NamedCurves.nistP384,
                Q = new ECPoint { X = point.Slice(1, Coordinate).ToArray(), Y = point[(1 + Coordinate)..].ToArray() },
            });
            return key.VerifyData(message, plain, HashAlgorithmName.SHA384, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
        }
        // The second is what Windows says about a point that isn't on the curve.
        catch (Exception e) when (e is CryptographicException or PlatformNotSupportedException) { return false; }
    }

    /// <summary>The two numbers of a DER signature side by side.</summary>
    static byte[]? Plain(ReadOnlySpan<byte> signature)
    {
        try
        {
            var plain = new byte[2 * Coordinate];
            var whole = new AsnReader(signature.ToArray(), AsnEncodingRules.DER);
            var pair = whole.ReadSequence();
            whole.ThrowIfNotEmpty();
            for (var i = 0; i < 2; i++)
            {
                var n = pair.ReadIntegerBytes().Span;
                if (n[0] >= 0x80) return null; // negative
                if (n[0] == 0) n = n[1..];
                if (n.Length > Coordinate) return null;
                n.CopyTo(plain.AsSpan((i + 1) * Coordinate - n.Length));
            }
            pair.ThrowIfNotEmpty();
            return plain;
        }
        catch (AsnContentException) { return null; }
    }

    /// <summary>The public key of a certificate, byte for byte as it stands there.</summary>
    public static byte[] SpkiOf(ReadOnlyMemory<byte> certificate)
    {
        var tbs = new AsnReader(certificate, AsnEncodingRules.DER).ReadSequence().ReadSequence();
        var version = new Asn1Tag(TagClass.ContextSpecific, 0, isConstructed: true);
        if (tbs.PeekTag().HasSameClassAndValue(version)) tbs.ReadEncodedValue();
        for (var i = 0; i < 5; i++) tbs.ReadEncodedValue(); // serial number, algorithm, issuer, dates, subject
        return tbs.ReadEncodedValue().ToArray();
    }
}
