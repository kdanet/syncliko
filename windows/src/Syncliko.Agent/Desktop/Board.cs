using System.Runtime.InteropServices;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>A clipboard format. Those of Windows itself have a number and no name, all others get their number from the name.</summary>
readonly record struct Format(uint Id, string Name = "")
{
    public static readonly Format Bitmap = new(2), Dib = new(8), Text = new(13), Files = new(15), DibV5 = new(17);
}

/// <summary>Something an app copied, as it lay on the clipboard.</summary>
sealed record Raw(Format Format, byte[] Data, bool IsSecret);

/// <summary>Something an app copied, as it goes to the other devices.</summary>
sealed record Copied(string Kind, string Mime, byte[] Data, bool IsSecret);

/// <summary>Something for the clipboard: the same content in one or more formats, best first, and marks for other programs.</summary>
/// <param name="Until">When it is too old for that, on <see cref="Clock.Running"/>.</param>
sealed record Put(IReadOnlyList<(Format Format, byte[] Data)> Formats, long Until)
{
    /// <summary>How many changes of the clipboard there were when this was still the newest copy, see <see cref="IDesktop.Changes"/>. What a program has copied since is newer.</summary>
    public long After { get; init; } = long.MaxValue;
    /// <summary>Hears whether it got there.</summary>
    public TaskCompletionSource<bool>? Written { get; init; }
}

/// <summary>What of the clipboard is read, and what is put there. Without Windows itself, so it can be tested anywhere.</summary>
static class Board
{
    /// <summary>Marks what we wrote ourselves. The window marks an invite with it, too.</summary>
    public const string Own = "Syncliko";

    // How programs mark secrets. Chrome, Bitwarden and KeePass each use others of these.
    const string Excluded = "ExcludeClipboardContentFromMonitorProcessing", Ignored = "Clipboard Viewer Ignore";
    const string InHistory = "CanIncludeInClipboardHistory", InCloud = "CanUploadToCloudClipboard";

    static bool Named(Format f, params ReadOnlySpan<string> names)
    {
        foreach (var n in names) if (f.Name.Equals(n, StringComparison.OrdinalIgnoreCase)) return true;
        return false;
    }

    static bool IsPicture(Format f) => IsFile(f) || f.Id is 2 or 8 or 17;
    /// <summary>A picture in the form of a file.</summary>
    static bool IsFile(Format f) => Named(f, "PNG", "image/png", "JFIF", "image/jpeg");
    static bool IsPng(Format f) => Named(f, "PNG", "image/png");

    public static bool IsOwn(IEnumerable<Format> all) => all.Any(f => Named(f, Own));

    /// <summary>Which of the formats to read, in the order Windows lists them, the one the program preferred first. Text, unless the copy really is a picture: Excel puts a
    /// picture of the cells before their text.</summary>
    public static Format? Choose(IReadOnlyList<Format> all)
    {
        var text = all.Any(f => f == Format.Text);
        var picture = all.Any(IsPicture);
        // Copied files come with their names as text; the files themselves are sent on purpose, not by copying.
        if (all.Contains(Format.Files) && !picture) return null;
        if (text && !(all.FirstOrDefault(f => f == Format.Text || IsFile(f)) is var first && IsFile(first))) return Format.Text;
        if (!picture) return null;
        if (all.FirstOrDefault(IsPng) is { Id: not 0 } png) return png;
        if (all.FirstOrDefault(IsFile) is { Id: not 0 } jpeg) return jpeg;
        // Windows makes the missing ones of these three; the one the program itself wrote stands first. It makes both others from CF_BITMAP.
        return all.First(IsPicture) is { Id: 17 } v5 ? v5 : Format.Dib;
    }

    /// <summary>Any one of the marks is enough.</summary>
    /// <param name="read">the content of a format</param>
    public static bool IsSecret(IReadOnlyList<Format> all, Func<Format, byte[]?> read) =>
        all.Any(f => Named(f, Excluded, Ignored) || Named(f, InHistory, InCloud) && read(f) is { Length: >= 4 } no && BitConverter.ToUInt32(no) == 0);

    /// <summary>Null: nothing to send.</summary>
    public static Copied? Take(Raw raw)
    {
        if (raw.Format == Format.Text)
        {
            var chars = MemoryMarshal.Cast<byte, char>(raw.Data);
            if (chars.IndexOf('\0') is >= 0 and var end) chars = chars[..end];
            var text = System.Text.Encoding.UTF8.GetBytes(ClipRules.WireText(chars.ToString()));
            return Made("text", "text/plain;charset=utf-8", text, raw.IsSecret);
        }
        if (raw.Format.Name.Length > 0) return Pictures.TypeOf(raw.Data) is { } type ? Made("image", type, WithoutTail(raw.Data), raw.IsSecret) : null;
        return Pictures.FromDib(raw.Data) is { } p ? Made("image", "image/png", Pictures.ToPng(p), raw.IsSecret) : null;
    }

    static Copied? Made(string kind, string mime, byte[] data, bool secret) => data.Length is 0 or > Protocol.MaxClip ? null : new Copied(kind, mime, data, secret);

    /// <summary>Memory on the clipboard is often larger than what was asked for. A PNG says where it ends; whatever follows isn't part of the picture.</summary>
    static byte[] WithoutTail(byte[] file)
    {
        if (Pictures.TypeOf(file) != "image/png") return file;
        for (long at = 8; at + 12 <= file.Length;)
        {
            var next = at + 12 + System.Buffers.Binary.BinaryPrimitives.ReadUInt32BigEndian(file.AsSpan((int)at));
            if (next > file.Length) break;
            if (file.AsSpan((int)at + 4, 4).SequenceEqual("IEND"u8)) return next == file.Length ? file : file[..(int)next];
            at = next;
        }
        return file;
    }

    static readonly byte[] No = new byte[4];

    /// <summary>A clip in the formats Windows programs paste.</summary>
    /// <param name="echoes">what it looks like when another program copies it back</param>
    public static Put? ToPut(Clip clip, IDecoder decoder, long until, out IReadOnlyList<(string Kind, byte[] Data)> echoes)
    {
        var all = new List<(Format, byte[])>();
        var known = new List<(string, byte[])> { (clip.IsImage ? "image" : "text", clip.Content) };
        echoes = known;
        if (clip.Text is { } text) all.Add((Format.Text, WindowsText(text)));
        else if (clip.IsImage)
        {
            var type = Pictures.TypeOf(clip.Content);
            var pixels = type is null ? null : decoder.Decode(clip.Content);
            // Read back as a bitmap it becomes this very PNG again.
            var png = pixels is null ? null : Pictures.ToPng(pixels);
            if (png is not null) known.Add(("image", png));
            if (type == "image/png") all.Add((new(0, "PNG"), clip.Content));
            else if (png is not null) all.Add((new(0, "PNG"), png));
            if (pixels is not null) all.Add((Format.DibV5, Pictures.ToDibV5(pixels)));
            if (type == "image/jpeg") all.Add((new(0, "JFIF"), clip.Content));
        }
        if (all.Count == 0) return null;
        all.Add((new(0, Own), [1]));
        // "Without servers" must hold for Microsoft's cloud clipboard as well.
        all.Add((new(0, InCloud), No));
        if (clip.Header.Sensitive) all.AddRange([(new(0, Excluded), [1]), (new(0, InHistory), No), (new(0, Ignored), [1])]);
        return new Put(all, until);
    }

    /// <summary>UTF-16 with CRLF and a zero at the end.</summary>
    public static byte[] WindowsText(string text) => System.Text.Encoding.Unicode.GetBytes(text.Replace("\r\n", "\n").Replace("\n", "\r\n").Replace("\0", "") + '\0');
}

enum Verdict { New, Echo, /** Automatic sending stops for a minute. */ Storm }

/// <summary>Recognises our own clips when another bridge (a virtual machine, a remote desktop) brings them back, and stops if two bridges throw one copy back and
/// forth. The same as in linux/crates/desktop/src/board.rs.</summary>
sealed class Echo(Func<long> now)
{
    /// What is on the clipboard now, in all the forms in which it may come back.
    readonly List<Hash> _known = [];
    long _knownAt;
    readonly Queue<long> _bounces = [];
    long _stoppedUntil = long.MinValue;

    /// <summary>This is going to be there now. Only the last one counts: what was there before and is copied again is a new copy.</summary>
    /// <param name="isUnsure">It isn't clear yet whether it gets there, so what was there before may still come back, too.</param>
    public void Received(IEnumerable<(string Kind, byte[] Data)> forms, bool isUnsure = false)
    {
        Hash[] all = [.. forms.Select(f => ClipRules.EchoHash(f.Kind, f.Data)), .. isUnsure ? _known : []];
        Know(all);
    }

    void Know(params Hash[] forms)
    {
        _known.Clear();
        _known.AddRange(forms);
        _knownAt = now();
    }

    public Verdict Check(Copied c)
    {
        var (hash, t) = (ClipRules.EchoHash(c.Kind, c.Data), now());
        if (t < _stoppedUntil) return Verdict.Echo;
        if (!_known.Contains(hash) || t - _knownAt >= 15_000) { Know(hash); return Verdict.New; }
        _bounces.Enqueue(t);
        while (_bounces.TryPeek(out var first) && t - first > 10_000) _bounces.Dequeue();
        if (_bounces.Count < 6) return Verdict.Echo;
        _stoppedUntil = t + 60_000;
        _bounces.Clear();
        return Verdict.Storm;
    }
}

/// <summary>What waits for the clipboard: Windows refuses it on the lock screen, and other programs hold it for a while.</summary>
sealed class Waiting(Func<long> now)
{
    Put? _put;
    public bool IsLocked { get; set; }
    /// <summary>A program has copied something, and nobody knows yet whether that is a new copy.</summary>
    public bool IsUnsure { get; set; }

    public void Add(Put p) { Clear(); _put = p; }
    /// <summary>Something newer is there.</summary>
    public void Clear() => Done(false);
    /// <summary>It is there, or comes no more.</summary>
    public void Done(bool isThere) { _put?.Written?.TrySetResult(isThere); _put = null; }
    /// <summary>The change of this number was a new copy: whatever is older goes.</summary>
    public void Copied(long change) { if (_put is { } p && p.After < change) Clear(); }

    /// <summary>What can be written now. Too old, and it is forgotten: whoever unlocks the computer an hour later doesn't expect it.</summary>
    public Put? Due()
    {
        if (_put is { } p && now() > p.Until) Clear();
        return IsLocked || IsUnsure && _put?.After != long.MaxValue ? null : _put;
    }
}
