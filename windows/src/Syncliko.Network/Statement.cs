using System.Text;
using System.Text.Json;

namespace Syncliko.Network;

public enum Role { Limited, Full }

public enum StatementKind
{
    Start, Add, Remove,
    /// <summary>From a newer version. Kept and passed on, but it counts for nothing.</summary>
    Unknown,
}

/// <summary>A signed statement (§2): "I started this network", "I added this device", "these are out".</summary>
public sealed class Statement
{
    public const int MaxBytes = 65_536;
    static readonly byte[] Context = "syncliko-net-2\0"u8.ToArray();
    static readonly SortedSet<Hash> NoHashes = [];
    static readonly SortedSet<Key> NoKeys = [];

    public StatementKind Kind { get; private init; }
    public Hash Id { get; private init; }
    public Hash Net { get; private init; }
    public Key By { get; private init; }

    /// <summary>The signer's own start or add, by which it may sign. Its own id for a start.</summary>
    public Hash Via { get; private init; }

    // Start and add
    public byte[] Spki { get; private init; } = [];
    public string Name { get; private init; } = "";
    public string Os { get; private init; } = "";
    public Role Role { get; private init; } = Role.Full;
    public IReadOnlySet<Hash> After { get; private init; } = NoHashes;

    // Remove
    public IReadOnlySet<Key> Targets { get; private init; } = NoKeys;
    public IReadOnlySet<Hash> Keep { get; private init; } = NoHashes;

    /// <summary>Exactly what was signed.</summary>
    public byte[] Bytes { get; private init; } = [];
    public byte[] Signature { get; private init; } = [];

    /// <summary>The device a start or an add lets in.</summary>
    public Key? Entry { get; private init; }

    /// <summary>Names travel in statements without anything that JSON would escape or a terminal would act on.</summary>
    public static string CleanName(string name)
    {
        var clean = new StringBuilder();
        var bytes = 0;
        foreach (var rune in name.Trim().EnumerateRunes())
        {
            if (Rune.IsControl(rune)) continue;
            var r = rune.Value switch { '"' => new Rune('\''), '\\' => new Rune('/'), _ => rune };
            bytes += r.Utf8SequenceLength;
            if (bytes > 64) break;
            clean.Append(r);
        }
        return clean.Length == 0 ? "?" : clean.ToString();
    }

    public static Statement Start(IIdentity signer, string name, string os) =>
        Sign(signer, "start", Crypto.B64(signer.Spki), CleanName(name), CleanName(os), Nonce());

    public static Statement Add(IIdentity signer, Hash net, Hash via, byte[] spki, Role role, IEnumerable<Hash> after, string name, string os) =>
        Sign(signer, "add", net.ToString(), signer.Key.ToString(), via.ToString(), Crypto.B64(spki), role == Role.Full ? "full" : "limited", List(after),
            CleanName(name), CleanName(os), Nonce());

    public static Statement Remove(IIdentity signer, Hash net, Hash via, IEnumerable<Key> targets, IEnumerable<Hash> keep) =>
        Sign(signer, "remove", net.ToString(), signer.Key.ToString(), via.ToString(), List(targets.Select(k => k.Hash)), List(keep), Nonce());

    static string Nonce() => Crypto.B64(Crypto.Random(16));
    static string List(IEnumerable<Hash> items) => string.Join(',', items.Distinct().Order());

    static SortedSet<Hash>? Unlist(string text)
    {
        var all = new SortedSet<Hash>();
        if (text.Length == 0) return all;
        foreach (var part in text.Split(','))
        {
            if (Hash.Parse(part) is not { } h) return null;
            all.Add(h);
        }
        return all;
    }

    static Statement Sign(IIdentity signer, params string[] parts)
    {
        // None of the parts has anything to escape: names are clean, the rest is base64url.
        var bytes = Encoding.UTF8.GetBytes("[\"" + string.Join("\",\"", parts) + "\"]");
        return Parse(bytes, signer.Sign([.. Context, .. bytes])) ?? throw new InvalidOperationException("what we sign can be read");
    }

    /// <summary>Reads the bytes. Says nothing about the signature: see <see cref="IsSignedBy"/>.</summary>
    public static Statement? Parse(byte[] bytes, byte[] signature)
    {
        // Without escapes there is only one way to read an array of strings, in any language.
        if (bytes.Length > MaxBytes || bytes.AsSpan().Contains((byte)'\\') || Strings(bytes) is not { Count: > 0 } p) return null;
        var id = Crypto.Sha256(bytes);
        if (p[0] == "start")
        {
            if (p.Count < 5 || Crypto.Unb64(p[1]) is not { } own) return null;
            var key = Key.OfSpki(own);
            return new Statement { Kind = StatementKind.Start, Id = id, Net = id, By = key, Via = id, Spki = own, Entry = key, Name = p[2], Os = p[3], Bytes = bytes, Signature = signature };
        }
        if (p.Count < 4 || Hash.Parse(p[1]) is not { } net || Key.Parse(p[2]) is not { } by || Hash.Parse(p[3]) is not { } via) return null;
        switch (p[0])
        {
            case "add":
                if (p.Count < 10 || Crypto.Unb64(p[4]) is not { } spki || Unlist(p[6]) is not { } after) return null;
                Role role;
                if (p[5] == "full") role = Role.Full;
                else if (p[5] == "limited") role = Role.Limited;
                else return null;
                return new Statement
                {
                    Kind = StatementKind.Add, Id = id, Net = net, By = by, Via = via, Spki = spki, Entry = Key.OfSpki(spki), Role = role, After = after, Name = p[7], Os = p[8],
                    Bytes = bytes, Signature = signature,
                };
            case "remove":
                if (p.Count < 7 || Unlist(p[4]) is not { } targets || Unlist(p[5]) is not { } keep) return null;
                return new Statement
                {
                    Kind = StatementKind.Remove, Id = id, Net = net, By = by, Via = via, Targets = new SortedSet<Key>(targets.Select(h => new Key(h))), Keep = keep,
                    Bytes = bytes, Signature = signature,
                };
            default:
                return new Statement { Kind = StatementKind.Unknown, Id = id, Net = net, By = by, Via = via, Bytes = bytes, Signature = signature };
        }
    }

    static List<string>? Strings(byte[] json)
    {
        try
        {
            var all = new List<string>();
            var r = new Utf8JsonReader(json);
            if (!r.Read() || r.TokenType != JsonTokenType.StartArray) return null;
            while (r.Read() && r.TokenType == JsonTokenType.String) all.Add(r.GetString()!);
            // Nothing may follow the end of the array.
            return r.TokenType == JsonTokenType.EndArray && r.CurrentDepth == 0 && !r.Read() ? all : null;
        }
        catch (Exception e) when (e is JsonException or InvalidOperationException) { return null; } // the latter: not UTF-8
    }

    public bool IsSignedBy(byte[] spki) => Key.OfSpki(spki) == By && Crypto.Verify(spki, [.. Context, .. Bytes], Signature);
}
