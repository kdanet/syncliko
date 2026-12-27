using System.Text;
using System.Text.Json.Serialization;

namespace Syncliko.Network;

/// <summary>What precedes the content of a copy (§7).</summary>
public sealed record ClipHeader
{
    /// <summary>ms since copying, set when the frame is written.</summary>
    public required ulong Age { get; init; }
    public required long CreatedAt { get; init; }
    public required string Id { get; init; }
    /// <summary>`text`, `url` or `image`.</summary>
    public required string Kind { get; init; }
    public required string Mime { get; init; }
    public required string Net { get; init; }
    /// <summary>The keys of the only devices it is meant for.</summary>
    public List<string>? Only { get; init; }
    public required string Origin { get; init; }
    public required bool Sensitive { get; init; }
    public required string Sha256 { get; init; }
    public required ulong Size { get; init; }
    public required ulong Stamp { get; init; }
    /// <summary>Who has it, gets it directly or shouldn't get it: first characters of their keys.</summary>
    public List<string> To { get; set; } = []; // `init` would lose the empty list when the key is missing
}

/// <summary>A copy with its content.</summary>
public sealed record Clip(ClipHeader Header, byte[] Content)
{
    [JsonIgnore] public bool IsImage => Header.Kind == "image";

    /// <summary>Null for an image.</summary>
    [JsonIgnore] public string? Text => IsImage ? null : ClipRules.Utf8(Content);

    static Clip Of(string kind, string mime, byte[] content, bool secret, long createdAt) => new(new ClipHeader
    {
        Age = 0, CreatedAt = createdAt, Id = Crypto.B64(Crypto.Random(16)), Kind = kind, Mime = mime, Net = "", Origin = "", Sensitive = secret,
        Sha256 = ClipRules.Hex(Crypto.Sha256(content)), Size = (ulong)content.Length, Stamp = 0,
    }, content);

    /// <summary>A text or a link copied here.</summary>
    public static Clip OfText(string text, bool secret = false, long? createdAt = null) =>
        ClipRules.IsLink(text)
            ? Of("url", "text/uri-list", Encoding.UTF8.GetBytes(ClipRules.WireText(text)), secret, createdAt ?? Clock.Wall())
            : Of("text", "text/plain;charset=utf-8", Encoding.UTF8.GetBytes(ClipRules.WireText(text)), secret, createdAt ?? Clock.Wall());

    /// <summary>An image copied here: PNG or JPEG, others may not be able to show anything else.</summary>
    public static Clip OfImage(string mime, byte[] content, bool secret = false, long? createdAt = null) => Of("image", mime, content, secret, createdAt ?? Clock.Wall());
}

public static class ClipRules
{
    /// <summary>Greater stamps are a protocol error: beyond 2^53 JSON parsers disagree.</summary>
    public const ulong MaxStamp = 1UL << 52;

    static readonly UTF8Encoding Strict = new(false, throwOnInvalidBytes: true);

    internal static string? Utf8(byte[] bytes)
    {
        try { return Strict.GetString(bytes); }
        catch (DecoderFallbackException) { return null; }
    }

    public static string Hex(Hash hash) => Convert.ToHexStringLower(hash.ToBytes());

    /// <summary>Text as it travels: LF line ends.</summary>
    public static string WireText(string text) => text.Contains('\r') ? text.Replace("\r\n", "\n").Replace('\r', '\n') : text;

    /// <summary>For recognising our own clip when another clipboard bridge brings it back slightly changed.</summary>
    public static Hash EchoHash(string kind, byte[] content) =>
        kind != "image" && Utf8(content) is { } text ? Crypto.Sha256(Encoding.UTF8.GetBytes(WireText(text).TrimEnd('\n'))) : Crypto.Sha256(content);

    /// <summary>True if the trimmed text is a single web link; the same rule on every platform.</summary>
    public static bool IsLink(string text)
    {
        if (text.Length > 8_192 || Encoding.UTF8.GetByteCount(text) > 32_768) return false;
        var t = text.AsSpan().Trim();
        ReadOnlySpan<char> rest;
        if (StartsWith(t, "https://")) rest = t[8..];
        else if (StartsWith(t, "http://")) rest = t[7..];
        else return false;
        foreach (var c in rest) if (char.IsWhiteSpace(c)) return false;
        var end = rest.IndexOfAny('/', '?', '#');
        var host = end < 0 ? rest : rest[..end];
        host = host[(host.LastIndexOf('@') + 1)..];
        var port = host.IndexOf(':');
        return (port < 0 ? host : host[..port]).Length > 0;
    }

    static bool StartsWith(ReadOnlySpan<char> text, string scheme) => text.Length >= scheme.Length && Ascii.EqualsIgnoreCase(text[..scheme.Length], scheme);
}

/// <summary>What a device says about its current copy in its hello.</summary>
sealed record Current
{
    public required ulong Age { get; init; }
    public required string Id { get; init; }
    public required string Origin { get; init; }
    public required ulong Stamp { get; init; }
}

/// <summary>Which copy is the current one. `running` is <see cref="Clock.Running"/>, a clock that doesn't stop while the device sleeps.</summary>
sealed class ClipOrder
{
    internal readonly record struct Copy(ulong Stamp, string Origin, string Id, long At);
    Copy? _current;
    public Copy? Current => _current;

    public ulong Highest { get; private set; }

    /// <summary>A new network starts from the wall clock.</summary>
    public void Reset() { _current = null; Highest = 0; }

    /// <summary>A copy made here: its stamp is above every stamp seen before.</summary>
    public ulong Copied(string id, string origin, long wall, long running)
    {
        Highest = Math.Max((ulong)Math.Max(wall, 0), Highest + 1);
        _current = new Copy(Highest, origin, id, running);
        return Highest;
    }

    /// <summary>The place of a copy, if it is still the current one.</summary>
    public ulong? StampOf(string id) => _current is { } c && c.Id == id ? c.Stamp : null;

    /// <summary>The copy made here was none.</summary>
    public void TakeBack(Copy? before) => _current = before;

    /// <summary>Learnt from a header or a hello. False: out of range, a protocol error.</summary>
    public bool Learn(ulong stamp)
    {
        if (stamp > ClipRules.MaxStamp) return false;
        Highest = Math.Max(Highest, stamp);
        return true;
    }

    static int Compare(ulong stamp, string origin, ulong otherStamp, string otherOrigin) =>
        stamp != otherStamp ? stamp.CompareTo(otherStamp) : string.CompareOrdinal(origin, otherOrigin);

    /// <summary>Whether a received clip goes on the clipboard; otherwise only to Recent.</summary>
    public bool Received(ulong stamp, string origin, string id, ulong age, long running)
    {
        Learn(stamp);
        if (_current is { } c && (c.Id == id || Compare(stamp, origin, c.Stamp, c.Origin) <= 0)) return false;
        _current = new Copy(stamp, origin, id, Clock.Before(running, age));
        return true;
    }

    public Current? Now(long running) =>
        _current is { } c ? new Current { Age = (ulong)Math.Max(running - c.At, 0), Id = c.Id, Origin = c.Origin, Stamp = c.Stamp } : null;

    /// <summary>The same clip came with a greater stamp: its holder raised it.</summary>
    public void Raised(string id, ulong stamp)
    {
        if (_current is not { } c || c.Id != id || c.Stamp >= stamp || stamp > ClipRules.MaxStamp) return;
        _current = c with { Stamp = stamp };
        Highest = Math.Max(Highest, stamp);
    }

    /// <summary>On a new connection: if our copy is the younger one but has the lower stamp, a clock is wrong and ours moves up. Returns the
    /// new stamp then. The other side does the same with the roles swapped.</summary>
    public ulong? Settle(Current? theirs, long running)
    {
        if (_current is not { } c || theirs is null || c.Id == theirs.Id) return null;
        var mine = (ulong)Math.Max(running - c.At, 0);
        if (mine + 1000 >= theirs.Age || Compare(c.Stamp, c.Origin, theirs.Stamp, theirs.Origin) >= 0) return null;
        Highest++;
        _current = c with { Stamp = Highest };
        return Highest;
    }
}
