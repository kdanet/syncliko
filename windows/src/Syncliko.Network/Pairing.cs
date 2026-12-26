using System.Buffers.Binary;
using System.Text;

namespace Syncliko.Network;

/// <summary>What the user did: scanned or pasted an invite, or picked a device from a list and compares digits.</summary>
public enum How : byte { Invite = 0, Compare = 1 }

/// <summary>The arithmetic of a pairing (§5): both sides commit to random numbers before revealing them, so nobody can search for a key that
/// yields a wanted code.</summary>
public static class PairingCode
{
    public static Hash Commit(Key joiner, Key inviter, Hash nonce) => Crypto.Sha256("commit"u8.ToArray(), joiner.ToBytes(), inviter.ToBytes(), nonce.ToBytes());

    /// <summary>Everything both sides have seen. `start` and `answer` are the headers as sent.</summary>
    public static Hash Transcript(How how, Key joiner, Key inviter, byte[] start, byte[] answer, Hash joinerNonce, Hash inviterNonce) =>
        Crypto.Sha256("syncliko-pair-2"u8.ToArray(), [(byte)how], joiner.ToBytes(), inviter.ToBytes(), Crypto.Sha256(start).ToBytes(), Crypto.Sha256(answer).ToBytes(),
            joinerNonce.ToBytes(), inviterNonce.ToBytes());

    /// <summary>The six digits both screens show, as "123 456".</summary>
    public static string Digits(Hash transcript)
    {
        var n = BinaryPrimitives.ReadUInt64BigEndian(Crypto.Sha256("sas"u8.ToArray(), transcript.ToBytes()).ToBytes()) % 1_000_000;
        return $"{n / 1000:000} {n % 1000:000}";
    }

    public static Hash JoinerProof(byte[] token, Hash transcript) => Crypto.Hmac256(token, "J"u8.ToArray(), transcript.ToBytes());
    public static Hash InviterProof(byte[] token, Hash transcript) => Crypto.Hmac256(token, "I"u8.ToArray(), transcript.ToBytes());
}

/// <summary>`syncliko://pair/&lt;base32&gt;`: what a QR code or a pasted link carries.</summary>
public sealed record Invite(Key Key, byte[] Token, int Port, IReadOnlyList<string> Hosts)
{
    const string Scheme = "syncliko://pair/";
    const string Alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    const int TokenSize = 16;
    const int Fixed = 1 + Hash.Size + TokenSize + 2;

    public static Invite New(Key key, int port, IReadOnlyList<string> hosts) => new(key, Crypto.Random(TokenSize), port, hosts);

    public string Url
    {
        get
        {
            List<byte> b = [Protocol.Version, .. Key.ToBytes(), .. Token, (byte)(Port >> 8), (byte)Port];
            foreach (var h in Hosts)
            {
                if (h.Length is 0 or > 255 || !Ascii.IsValid(h)) continue;
                b.Add((byte)h.Length);
                b.AddRange(Encoding.ASCII.GetBytes(h));
            }
            return Scheme + Base32([.. b]);
        }
    }

    public static Invite? Parse(string text)
    {
        text = text.Trim();
        if (!text.StartsWith(Scheme, StringComparison.Ordinal) || Unbase32(text[Scheme.Length..]) is not { } b || b.Length < Fixed || b[0] != Protocol.Version) return null;
        var hosts = new List<string>();
        for (var at = Fixed; at < b.Length;)
        {
            var end = at + 1 + b[at];
            if (b[at] == 0 || end > b.Length) return null;
            var host = b.AsSpan(at + 1, b[at]);
            foreach (var c in host) if (c is <= 0x20 or >= 0x7f) return null;
            hosts.Add(Encoding.ASCII.GetString(host));
            at = end;
        }
        var port = b[Fixed - 2] << 8 | b[Fixed - 1];
        return port == 0 ? null : new Invite(new Key(new Hash(b.AsSpan(1, Hash.Size))), b[(1 + Hash.Size)..(Fixed - 2)], port, hosts);
    }

    static string Base32(byte[] bytes)
    {
        var text = new StringBuilder();
        int buffer = 0, bits = 0;
        foreach (var b in bytes)
        {
            buffer = buffer << 8 | b;
            bits += 8;
            while (bits >= 5) { bits -= 5; text.Append(Alphabet[buffer >> bits & 31]); }
            buffer &= (1 << bits) - 1;
        }
        if (bits > 0) text.Append(Alphabet[buffer << (5 - bits) & 31]);
        return text.ToString();
    }

    static byte[]? Unbase32(string text)
    {
        var bytes = new List<byte>();
        int buffer = 0, bits = 0;
        foreach (var c in text)
        {
            var n = Alphabet.IndexOf(c is >= 'a' and <= 'z' ? (char)(c - 32) : c);
            if (n < 0) return null;
            buffer = buffer << 5 | n;
            bits += 5;
            if (bits >= 8) { bits -= 8; bytes.Add((byte)(buffer >> bits)); buffer &= (1 << bits) - 1; }
        }
        return buffer == 0 && bits < 5 ? [.. bytes] : null;
    }
}

public enum PairError
{
    /// <summary>Not an invite.</summary>
    BadInvite,
    /// <summary>Nobody answered.</summary>
    Unreachable,
    /// <summary>Closed, expired or used already.</summary>
    Expired,
    Busy,
    Declined,
    /// <summary>Both devices are in networks of their own.</summary>
    TwoNetworks,
    /// <summary>Somebody may be in the middle.</summary>
    Suspicious,
    Lost,
    NotAllowed,
}

public static class PairErrors
{
    /// <summary>The same words as on Linux, for the command line. The window has its own.</summary>
    public static string Text(this PairError e) => e switch
    {
        PairError.BadInvite => "this isn't a Syncliko invite",
        PairError.Unreachable => "the other device can't be reached",
        PairError.Expired => "the code has expired or was used already",
        PairError.Busy => "the other device is pairing with somebody else",
        PairError.Declined => "declined on the other device",
        PairError.TwoNetworks => "both devices already belong to different networks; let one of them leave its network first",
        PairError.Suspicious => "the check failed: somebody may be interfering. Start again with a new code",
        PairError.Lost => "the connection was lost",
        _ => "this device may not add others",
    };

    internal static string Code(this PairError e) => e switch
    {
        PairError.Expired => "expired", PairError.Busy => "busy", PairError.Declined => "declined", PairError.TwoNetworks => "twoNetworks", PairError.Suspicious => "mismatch",
        _ => "failed",
    };

    internal static PairError FromCode(string code) => code switch
    {
        "expired" => PairError.Expired, "busy" => PairError.Busy, "declined" => PairError.Declined, "twoNetworks" => PairError.TwoNetworks, "mismatch" => PairError.Suspicious,
        _ => PairError.Lost,
    };
}

sealed class PairingException(PairError error) : Exception(error.Text()) { public PairError Error { get; } = error; }

/// <summary>How a device describes itself while pairing.</summary>
sealed record Card(string Name, string Os, bool Headless, Hash? Net, uint Devices);

/// <summary>The steps of a pairing, without the connection it runs on. A step that fails throws a <see cref="PairingException"/>.</summary>
sealed class Pairing
{
    readonly How _how;
    readonly Key _me, _peer;
    readonly byte[]? _token;
    readonly Hash _nonce = Hash.Random();
    readonly Hash _commit;
    readonly byte[] _start;
    byte[] _answer = [];
    Hash? _theirs, _transcript;

    public bool IsJoiner { get; }
    public Card Mine { get; set; }
    public Card Other { get; set; } = new("", "", false, null, 0);
    public bool SaidYes { get; set; }
    public bool HeardYes { get; set; }

    /// <summary>The message this side begins with.</summary>
    public Message First { get; }

    /// <summary>The joining side.</summary>
    public Pairing(How how, Key me, Key peer, byte[]? token, Card mine)
    {
        (IsJoiner, _how, _me, _peer, _token, Mine) = (true, how, me, peer, token, mine);
        _commit = PairingCode.Commit(me, peer, _nonce);
        First = new PairStart
        {
            Commit = _commit.ToString(), Devices = mine.Devices, Headless = mine.Headless, How = Name(how), Name = mine.Name, Net = mine.Net?.ToString(), Os = mine.Os,
            V = Protocol.Version,
        };
        _start = First.Encode().Header;
    }

    /// <summary>The side whose window is open. `how` is what its user chose, `raw` the header as it came.</summary>
    public Pairing(How how, Key me, Key peer, byte[]? token, Card mine, PairStart s, byte[] raw)
    {
        (_how, _me, _peer, _token, Mine, _start) = (how, me, peer, token, mine, raw);
        if (s.How != Name(how)) throw new PairingException(PairError.Expired);
        _commit = Read(s.Commit);
        Other = new Card(s.Name, s.Os, s.Headless, s.Net is null ? null : Read(s.Net), s.Devices);
        CheckNetworks();
        First = new PairNonce { Devices = mine.Devices, Headless = mine.Headless, Name = mine.Name, Net = mine.Net?.ToString(), Nonce = _nonce.ToString(), Os = mine.Os };
        _answer = First.Encode().Header;
    }

    static string Name(How how) => how == How.Invite ? "invite" : "compare";
    static Hash Read(string text) => Hash.Parse(text) ?? throw new PairingException(PairError.Suspicious);

    void CheckNetworks() { if (Mine.Net is { } a && Other.Net is { } b && a != b) throw new PairingException(PairError.TwoNetworks); }

    Hash Conclude(Hash theirs)
    {
        _theirs = theirs;
        var t = IsJoiner
            ? PairingCode.Transcript(_how, _me, _peer, _start, _answer, _nonce, theirs)
            : PairingCode.Transcript(_how, _peer, _me, _start, _answer, theirs, _nonce);
        _transcript = t;
        return t;
    }

    public Message Nonce(PairNonce n, byte[] raw)
    {
        if (!IsJoiner || _theirs is not null) throw new PairingException(PairError.Suspicious);
        Other = new Card(n.Name, n.Os, n.Headless, n.Net is null ? null : Read(n.Net), n.Devices);
        CheckNetworks();
        _answer = raw;
        var t = Conclude(Read(n.Nonce));
        return new PairReveal { Nonce = _nonce.ToString(), Proof = _token is null ? null : PairingCode.JoinerProof(_token, t).ToString() };
    }

    public Message Reveal(PairReveal r)
    {
        if (IsJoiner || _theirs is not null) throw new PairingException(PairError.Suspicious);
        var n = Read(r.Nonce);
        if (PairingCode.Commit(_peer, _me, n) != _commit) throw new PairingException(PairError.Suspicious);
        var t = Conclude(n);
        if (_token is null) return new PairPending();
        if (!Matches(r.Proof, PairingCode.JoinerProof(_token, t))) throw new PairingException(PairError.Expired);
        return new PairPending { Proof = PairingCode.InviterProof(_token, t).ToString() };
    }

    public void Pending(PairPending p)
    {
        if (!IsJoiner || _transcript is not { } t || _token is not null && !Matches(p.Proof, PairingCode.InviterProof(_token, t))) throw new PairingException(PairError.Suspicious);
    }

    static bool Matches(string? proof, Hash wanted) => Crypto.Same(Crypto.Unb64(proof) ?? [], wanted.ToBytes());

    public string Digits => _transcript is { } t ? PairingCode.Digits(t) : "";
    public bool IsReady => _transcript is not null;

    /// <summary>Whether this side adds the other one. With no network yet, the inviting side starts one.</summary>
    public bool Adds => (Mine.Net, Other.Net) switch { (not null, null) => true, (null, not null) => false, _ => !IsJoiner };

    public Message Confirm => new PairConfirm { Net = Mine.Net?.ToString() };
}
