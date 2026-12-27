using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>Something that was copied.</summary>
sealed record Entry
{
    /// <summary>SHA-256 of the content, and the name of its file.</summary>
    public required string Id { get; init; }
    /// <summary>`text`, `url` or `image`.</summary>
    public required string Kind { get; init; }
    public required string Mime { get; init; }
    public bool Secret { get; init; }
    public long Size { get; init; }
    /// <summary>Wall clock in ms.</summary>
    public long At { get; init; }
    /// <summary>Copied here; otherwise it came from `Peer`.</summary>
    public bool Sent { get; init; }
    /// <summary>Whom it came from or went to. Null: it was copied here and nobody was there.</summary>
    public string? Peer { get; init; }
    public bool Pinned { get; init; }
    /// <summary>The beginning of a text on one line.</summary>
    public string Preview { get; set; } = "";
}

/// <summary>recent/index.json</summary>
sealed record SavedRecent
{
    public int Limit { get; set; } = 30;
    /// <summary>Secrets show as "Password or code" until they are revealed.</summary>
    public bool Hides { get; set; } = true;
    /// <summary>The keys for quick paste; empty: none.</summary>
    public string Shortcut { get; set; } = Recent.DefaultShortcut;
    public List<Entry> Clips { get; set; } = [];
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(SavedRecent))]
sealed partial class RecentJson : JsonSerializerContext;

/// <summary>Recent: what was copied lately, here and on the other devices. An index and one file per content in the folder of the agent, which only its user can look
/// into: passwords are in there, too. The same as linux/crates/cli/src/recent.rs, by the rules of the Mac. May be used on any thread.</summary>
sealed class Recent
{
    /// <summary>How many clips are kept besides the pinned ones.</summary>
    public static readonly int[] Limits = [0, 30, 100];
    /// <summary>Ctrl+Alt+V as on the Mac would take "Paste special" from Word and Excel.</summary>
    public const string DefaultShortcut = "Win+Alt+V";
    /// <summary>How long something deleted can be brought back, in ms.</summary>
    public const long Undoable = 10_000;
    /// Characters of a text that the index has.
    const int Beginning = 400;
    const string Index = "index.json";

    readonly string _folder;
    readonly Func<long> _now;
    readonly Lock _lock = new();
    readonly SavedRecent _saved;
    List<Entry> _clips;
    /// What can be brought back, and the limit before it was lowered.
    List<Entry> _removed = [];
    int? _limitBefore;
    long _removedAt;

    /// <summary>What can't be read is left out: Recent isn't worth stopping for.</summary>
    public Recent(string state, Func<long>? now = null)
    {
        (_folder, _now) = (Path.Combine(state, "recent"), now ?? Clock.Running);
        SavedRecent? saved = null;
        try { saved = JsonSerializer.Deserialize(File.ReadAllBytes(Path.Combine(_folder, Index)), RecentJson.Default.SavedRecent); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { }
        _saved = saved ?? new();
        _clips = [.. _saved.Clips.Where(e => e is not null && IsName(e.Id) && new FileInfo(FileOf(e)) is { Exists: true } f && f.Length == e.Size)];
        Sweep();
    }

    static bool IsName(string id) => id.Length == 64 && id.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    public int Limit { get { lock (_lock) return _saved.Limit; } }
    public bool Hides { get { lock (_lock) return _saved.Hides; } }
    public string Shortcut { get { lock (_lock) return _saved.Shortcut; } }
    /// <summary>How many <see cref="Undo"/> would bring back.</summary>
    public int Removed { get { lock (_lock) return IsUndoable ? _removed.Count : 0; } }
    bool IsUndoable => _removed.Count > 0 && _now() - _removedAt < Undoable;

    /// <summary>Where its content is.</summary>
    public string FileOf(Entry e) => Path.Combine(_folder, e.Id);

    /// <summary>Pinned ones first, the newest first in each group.</summary>
    public IReadOnlyList<Entry> All { get { lock (_lock) return [.. _clips.Where(e => e.Pinned), .. _clips.Where(e => !e.Pinned)]; } }

    /// <summary>With its content; null if somebody has changed or removed the file.</summary>
    public (Entry Entry, byte[] Content)? Read(string id)
    {
        Entry? e;
        lock (_lock) e = _clips.Find(c => c.Id == id);
        if (e is null) return null;
        try { return File.ReadAllBytes(FileOf(e)) is var content && ClipRules.Hex(Crypto.Sha256(content)) == e.Id ? (e, content) : null; }
        catch (Exception x) when (x is IOException or UnauthorizedAccessException) { return null; }
    }

    /// <summary>Something was copied. The same content again only moves up, and stays pinned.</summary>
    public void Add(Clip clip, long at, bool sent, string? peer)
    {
        var h = clip.Header;
        var id = ClipRules.Hex(Crypto.Sha256(clip.Content));
        lock (_lock)
        {
            var old = _clips.Find(c => c.Id == id);
            if (_saved.Limit == 0 && old?.Pinned != true || old?.At > at) return;
            var e = new Entry { Id = id, Kind = h.Kind, Mime = h.Mime, Secret = h.Sensitive, Size = clip.Content.Length, At = at, Sent = sent, Peer = peer, Pinned = old?.Pinned == true, Preview = clip.IsImage ? "" : PreviewOf(clip.Content) };
            if (new FileInfo(FileOf(e)) is not { Exists: true } f || f.Length != e.Size) { PrivateFile.MakeFolder(_folder); PrivateFile.Write(FileOf(e), clip.Content); }
            _clips.RemoveAll(c => c.Id == id);
            var place = _clips.FindIndex(c => c.At <= at);
            _clips.Insert(place < 0 ? _clips.Count : place, e);
            Trim();
            Save();
        }
    }

    public void Pin(string id, bool on)
    {
        lock (_lock)
        {
            var i = _clips.FindIndex(c => c.Id == id);
            if (i < 0) return;
            _clips[i] = _clips[i] with { Pinned = on };
            // Unpinned past the limit, it's gone at once. That can be undone like any other removal.
            Offer(Trim());
            Save();
        }
    }

    /// <summary>Without ids: everything that isn't pinned.</summary>
    public void Forget(IReadOnlyList<string> ids)
    {
        lock (_lock)
        {
            var gone = _clips.Where(e => ids.Count == 0 ? !e.Pinned : ids.Contains(e.Id)).ToList();
            _clips.RemoveAll(gone.Contains);
            Offer(gone);
            Save();
        }
    }

    public void Undo()
    {
        lock (_lock)
        {
            var (back, before) = IsUndoable ? (_removed, _limitBefore) : ([], null);
            (_removed, _limitBefore) = ([], null);
            if (before is { } l) _saved.Limit = l;
            foreach (var e in back)
            {
                // The same may have been copied again since; it keeps the pin then.
                var i = _clips.FindIndex(c => c.Id == e.Id);
                if (i < 0) _clips.Add(e); else if (e.Pinned) _clips[i] = _clips[i] with { Pinned = true };
            }
            _clips = [.. _clips.OrderByDescending(e => e.At)];
            Trim();
            Save();
        }
    }

    /// <summary>The settings; null stays as it is.</summary>
    public void Change(int? limit, bool? hides, string? shortcut)
    {
        lock (_lock)
        {
            var before = _saved.Limit;
            if (limit is { } l) _saved.Limit = Math.Clamp(l, 0, Limits[^1]);
            if (hides is { } h) _saved.Hides = h;
            if (shortcut is not null) _saved.Shortcut = shortcut;
            if (Trim() is { Count: > 0 } gone)
            {
                Offer(gone);
                _limitBefore ??= before;
            }
            else if (limit is not null) _limitBefore = null; // chosen since: an undo mustn't change it back
            Save();
        }
    }

    /// <summary>Deletes for good what can't be brought back any more. True if there was something.</summary>
    public bool Expire()
    {
        lock (_lock)
        {
            if (_removed.Count == 0 || IsUndoable) return false;
            (_removed, _limitBefore) = ([], null);
            Sweep();
            return true;
        }
    }

    /// One after the other adds up, as long as the first can still be brought back.
    void Offer(List<Entry> gone)
    {
        if (gone.Count == 0) return;
        if (!IsUndoable) (_removed, _limitBefore) = ([], null);
        _removed.RemoveAll(r => gone.Any(g => g.Id == r.Id));
        _removed.AddRange(gone);
        _removedAt = _now();
    }

    List<Entry> Trim()
    {
        var room = _saved.Limit;
        var gone = _clips.Where(e => !e.Pinned && room-- <= 0).ToList();
        _clips.RemoveAll(gone.Contains);
        return gone;
    }

    void Save()
    {
        _saved.Clips = _clips;
        PrivateFile.MakeFolder(_folder);
        PrivateFile.Write(Path.Combine(_folder, Index), JsonSerializer.SerializeToUtf8Bytes(_saved, RecentJson.Default.SavedRecent));
        Sweep();
    }

    /// Removes contents that nothing refers to.
    void Sweep()
    {
        if (!Directory.Exists(_folder)) return;
        var keep = _clips.Concat(_removed).Select(e => e.Id).Append(Index).ToHashSet();
        foreach (var f in new DirectoryInfo(_folder).EnumerateFiles().Where(f => !keep.Contains(f.Name)))
            try { f.Delete(); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // the window reads it just now; the next time, then
    }

    // ---- looking for words

    /// <summary>The clips that have `words`; with the words around if one wouldn't see them at the beginning. Never looks into hidden ones: finding one by its text would give
    /// the text away. Reads whole files, so not on a thread that others wait for.</summary>
    public IReadOnlyList<(Entry Entry, string? Excerpt)> Search(string words, CancellationToken stop = default)
    {
        var (all, hides) = (All, Hides);
        var folds = new Folds();
        var needle = folds.Of(OneLine(words, int.MaxValue));
        if (needle.Length == 0) return [.. all.Select(e => (e, (string?)null))];
        var found = new List<(Entry, string?)>();
        foreach (var e in all)
        {
            stop.ThrowIfCancellationRequested();
            if (hides && e.Secret) continue;
            var at = folds.Of(e.Preview).IndexOf(needle, StringComparison.Ordinal);
            if (at >= 0) { found.Add((e, at <= 60 ? null : folds.Around(e.Preview, at))); continue; }
            if (e.Peer is { } p && folds.Of(p).Contains(needle, StringComparison.Ordinal)) { found.Add((e, null)); continue; }
            // Is there more than the preview has?
            if (e.Kind == "image" || e.Size <= Beginning) continue;
            string text;
            try { text = OneLine(Encoding.UTF8.GetString(File.ReadAllBytes(FileOf(e))), int.MaxValue); }
            catch (Exception x) when (x is IOException or UnauthorizedAccessException) { continue; }
            at = folds.Of(text).IndexOf(needle, StringComparison.Ordinal);
            if (at >= 0) found.Add((e, folds.Around(text, at)));
        }
        return found;
    }

    static string PreviewOf(byte[] content)
    {
        var part = content.AsSpan(0, Math.Min(content.Length, Beginning * 8));
        // A cut in the middle of a character isn't one.
        return OneLine(Encoding.UTF8.GetString(part).TrimEnd('\ufffd'), Beginning);
    }

    /// All white space as one blank.
    static string OneLine(string text, int most)
    {
        var s = new StringBuilder(Math.Min(text.Length, 1_024));
        var isBlank = false;
        var n = 0;
        foreach (var r in text.EnumerateRunes())
        {
            if (Rune.IsWhiteSpace(r)) { isBlank = s.Length > 0; continue; }
            if (isBlank) { if (n++ >= most) break; s.Append(' '); isBlank = false; }
            if (n++ >= most) break;
            s.Append(r.ToString());
        }
        return s.ToString();
    }

    /// <summary>Characters without case and accents, so that "елка" finds "Ёлка". Remembers them: a long text has the same ones again and again.</summary>
    sealed class Folds
    {
        readonly Dictionary<int, string> _known = [];

        string Of(Rune r)
        {
            if (_known.TryGetValue(r.Value, out var f)) return f;
            return _known[r.Value] = string.Concat(r.ToString().Normalize(NormalizationForm.FormD).Where(c => CharUnicodeInfo.GetUnicodeCategory(c) != UnicodeCategory.NonSpacingMark)).ToLowerInvariant();
        }

        public string Of(string text)
        {
            var s = new StringBuilder(text.Length);
            foreach (var r in text.EnumerateRunes()) s.Append(Of(r));
            return s.ToString();
        }

        /// <param name="at">in the folded text</param>
        public string Around(string text, int at)
        {
            var (length, start) = (0, 0);
            foreach (var r in text.EnumerateRunes())
            {
                length += Of(r).Length;
                if (length > at) break;
                start += r.Utf16SequenceLength;
            }
            var from = Math.Max(0, start - 20);
            if (from > 0 && char.IsLowSurrogate(text[from])) from--;
            // From the beginning of a word, if there is one before what was found.
            if (from > 0 && text.IndexOf(' ', from, start - from) is >= 0 and var blank && blank < start - 1) from = blank + 1;
            return (from == 0 ? "" : "…") + OneLine(text.Substring(from, Math.Min(text.Length - from, 440)), 220);
        }
    }
}
