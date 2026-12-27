using System.Collections.ObjectModel;
using System.Text;

namespace Syncliko.Client;

/// <summary>What quick paste needs from its panel.</summary>
public interface IPanel
{
    /// <summary>Goes away and gives the keyboard back to the program that had it.</summary>
    Task GiveBack();
    void Close();
}

/// <summary>Recent: what was copied lately, with search, pinning and undo. For the page in the window and for the panel of quick paste. Lives on the window's thread.</summary>
/// <param name="panel">Null for the page: there a clip is only copied.</param>
public sealed class RecentModel(AgentClient agent, Action<Uri> openPage, IPanel? panel = null) : Observable
{
    /// <summary>What the settings offer.</summary>
    public static readonly int[] Limits = [0, 30, 100];
    /// <summary>Word and Excel have a command of their own at Ctrl+Alt+V, so that isn't the first.</summary>
    public static readonly string[] Shortcuts = ["Win+Alt+V", "Ctrl+Alt+V", "Ctrl+Shift+Alt+V", ""];

    string _query = "", _notice = "";
    ClipRow? _selected;
    int _place;
    bool _showsPreview, _isLoaded;
    RecentList _list = new([]);
    /// <summary>The last look at the list, and what waits for its turn behind it.</summary>
    Task _looking = Task.CompletedTask, _turn = Task.CompletedTask;
    int _looks;

    /// <summary>Shorter in tests.</summary>
    internal TimeSpan Pause { get; init; } = TimeSpan.FromMilliseconds(120);
    static long Now => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    public bool IsPanel => panel is not null;
    public ObservableCollection<ClipRow> Clips { get; } = [];

    public string Query
    {
        get => _query;
        set
        {
            if (!Set(ref _query, value)) return;
            Raise(nameof(HasQuery));
            // Another search begins at the top.
            (_selected, _place) = (null, 0);
            _ = Refresh(value.Trim().Length > 0 ? Pause : TimeSpan.Zero);
        }
    }
    public bool HasQuery => _query.Length > 0;

    /// <summary>The clip that Enter takes. In the page there is none.</summary>
    public ClipRow? Selected
    {
        get => _selected;
        set
        {
            if (value is null && IsPanel && Clips.Count > 0) return; // the list says so while it is being changed
            if (_selected is { } old) old.IsSelected = false;
            if (value is not null) (value.IsSelected, _place) = (true, Math.Max(0, Clips.IndexOf(value)));
            if (Set(ref _selected, value)) _ = LoadPreview();
        }
    }

    // ---- why there is nothing, or not everything

    public bool IsEmpty => _isLoaded && Clips.Count == 0;
    string Gap => _list.Limit == 0 ? Texts.RecentOff : _list.Alone ? Texts.RecentAlone : _list.Paused ? Texts.RecentPaused : "";
    public string EmptyText => _query.Trim().Length > 0 ? Texts.NothingFound : Gap.Length > 0 ? Gap : Texts.RecentEmpty;
    /// <summary>Below the list, if there is one.</summary>
    public string Footnote => _notice.Length > 0 ? _notice : IsEmpty ? "" : Gap;
    public bool HasFootnote => Footnote.Length > 0;
    public bool CanUndo => _list.Removed > 0;
    public string UndoText => Texts.Undoable(_list.Removed);
    public bool HasFooter => HasFootnote || CanUndo;
    public bool CanClear => Clips.Any(c => !c.IsPinned) && _query.Trim().Length == 0;

    // ---- the settings, kept by the agent

    public IReadOnlyList<string> LimitNames { get; } = [.. Limits.Select(Texts.Clips)];
    public int LimitIndex
    {
        get => Math.Max(0, Array.IndexOf(Limits, _list.Limit));
        set { if (value >= 0 && value != LimitIndex) _ = Tell(Request.KeepLimit(Limits[value])); }
    }
    public bool Hides { get => _list.Hides; set { if (value != _list.Hides) _ = Tell(Request.KeepHides(value)); } }
    public IReadOnlyList<string> ShortcutNames { get; } = [.. Shortcuts.Select(s => s.Length == 0 ? Texts.ShortcutOff : s)];
    public int ShortcutIndex
    {
        get => Math.Max(0, Array.IndexOf(Shortcuts, _list.Shortcut));
        set { if (value >= 0 && value != ShortcutIndex) _ = Tell(Request.KeepShortcut(Shortcuts[value])); }
    }
    public Modifiers ShortcutModifiers => Shortcut.Parse(_list.Shortcut)?.Modifiers ?? Modifiers.None;
    public string ShortcutNote => _list.Refused ? Texts.ShortcutRefused : Texts.QuickPasteNote;

    // ---- the list

    /// <summary>Follows the agent for as long as somebody looks. Never starts it.</summary>
    public async Task Follow(CancellationToken cancel)
    {
        while (!cancel.IsCancellationRequested)
        {
            await using (var talk = await agent.Talk(Request.Watch(), cancel: cancel))
            {
                using var _ = cancel.Register(() => { var closing = talk.DisposeAsync(); });
                while (await talk.Next() is { } e) if (e is Fine or RecentChanged or not (Copied or Transfer or Failed or Notice)) await Refresh();
            }
            try { await Task.Delay(2_000, cancel); } catch (OperationCanceledException) { }
        }
    }

    public Task Refresh() => Refresh(TimeSpan.Zero);

    /// <param name="after">Not for every letter of a word.</param>
    Task Refresh(TimeSpan after) => _looking = Look(++_looks, after);

    async Task Look(int mine, TimeSpan after)
    {
        if (after > TimeSpan.Zero) await Task.Delay(after);
        if (mine != _looks) { await Later(); return; }
        var a = await agent.Ask(Request.Recent(_query.Trim()));
        if (mine != _looks) { await Later(); return; }
        switch (a)
        {
            case RecentList l: Show(l); break;
            case Failed f: Say(Texts.Say(f.Message)); break;
        }

        // Whoever waits for this look means the newest one.
        async Task Later() { while (!_looking.IsCompleted && mine != _looks) { var newest = _looking; await Task.WhenAny(newest, Task.Delay(5_000)); if (newest == _looking) break; } }
    }

    void Show(RecentList l)
    {
        (_list, _isLoaded) = (l, true);
        var (chosen, now) = (_selected?.Id, Now);
        Sync(Clips, l.Clips, (r, c) => r.Id == c.Id, c => new ClipRow(this, c.Id), (r, c) => r.Update(c, l.Hides, now));
        for (var i = 0; i < Clips.Count; i++) Clips[i].Number = i < 9 ? i + 1 : 0;
        if (IsPanel)
        {
            // By id, so that a clip which arrives meanwhile doesn't move the selection to another one. If it has gone, the next one takes its place.
            var row = Clips.FirstOrDefault(c => c.Id == chosen) ?? (Clips.Count > 0 ? Clips[Math.Min(_place, Clips.Count - 1)] : null);
            if (row is null) { _selected = null; Raise(nameof(Selected)); _ = LoadPreview(); }
            else { Selected = row; Raise(nameof(Selected)); }
        }
        Raise(""); // everything else
    }

    /// <summary>"5 min ago" grows old by itself.</summary>
    public void Tick() { foreach (var c in Clips) c.Tick(Now); }

    async Task<bool> Tell(Request r)
    {
        var a = await agent.Ask(r);
        if (a is Failed f) Say(Texts.Say(f.Message));
        await Refresh();
        return a is not Failed;
    }

    async void Say(string text)
    {
        _notice = text;
        Raise(nameof(Footnote)); Raise(nameof(HasFootnote)); Raise(nameof(HasFooter));
        await Task.Delay(5_000);
        if (_notice != text) return;
        _notice = "";
        Raise(nameof(Footnote)); Raise(nameof(HasFootnote)); Raise(nameof(HasFooter));
    }

    // ---- what somebody does

    /// <summary>One after the other, and not before the list is what it should be: keys may come faster than the search.</summary>
    async Task InTurn(Func<Task> act)
    {
        var (before, mine) = (_turn, new TaskCompletionSource());
        _turn = mine.Task;
        try { await before; await _looking; await act(); }
        finally { mine.SetResult(); }
    }

    Task InTurn(Action act) => InTurn(() => { act(); return Task.CompletedTask; });

    /// <summary>The arrow keys. Stops at both ends.</summary>
    public Task Move(int by) => InTurn(() => { if (Clips.Count > 0) Selected = Clips[Math.Clamp(_place + by, 0, Clips.Count - 1)]; });

    /// <summary>The shortcut once more. Begins again after the last one.</summary>
    public Task Next() => InTurn(() => { if (Clips.Count > 0) Selected = Clips[(_place + 1) % Clips.Count]; });

    /// <param name="paste">In the panel.</param>
    public Task PickSelected(bool paste = true) => InTurn(() => _selected is { } s ? Take(s, paste) : Task.CompletedTask);
    /// <param name="number">1 to 9</param>
    public Task PickNumber(int number) => InTurn(() => number <= Clips.Count ? Take(Clips[number - 1], true) : Task.CompletedTask);
    public Task PinSelected() => InTurn(() => _selected is { } s ? Pin(s) : Task.CompletedTask);
    public Task DeleteSelected() => InTurn(() => _selected is { } s ? Delete(s) : Task.CompletedTask);

    internal async Task Take(ClipRow c, bool paste)
    {
        if (panel is not null)
        {
            if (paste) await panel.GiveBack(); else panel.Close();
            await agent.Ask(Request.Pick(c.Id, paste));
            return;
        }
        if (!await Tell(Request.Pick(c.Id, false))) return;
        c.IsCopied = true;
        await Task.Delay(1_200);
        c.IsCopied = false;
    }

    internal Task Pin(ClipRow c) => Tell(Request.Pin(c.Id, !c.IsPinned));
    internal Task Delete(ClipRow c) => Tell(Request.Forget(c.Id));
    internal async Task Open(ClipRow c)
    {
        // The whole link: the row has only its beginning.
        if (c.Link is null || ClipRow.LinkOf((await Beginning(c.File, 32_768)).Text) is not { } link) return;
        panel?.Close();
        openPage(link);
    }

    public async void Undo() => await Tell(Request.Undo());
    public async void Clear() => await Tell(Request.Forget());

    /// <summary>Esc clears the search first. True: close the panel.</summary>
    public bool Escape()
    {
        if (!HasQuery) return true;
        Query = "";
        return false;
    }

    /// <summary>The panel opens again: as if for the first time.</summary>
    public Task Start()
    {
        (_query, _selected, _place) = ("", null, 0);
        foreach (var c in Clips) c.Reset();
        Raise(nameof(Query)); Raise(nameof(HasQuery));
        return Refresh();
    }

    // ---- the selected clip in full

    /// <summary>Laying out megabytes would take seconds.</summary>
    const int MostShown = 10_000;

    public bool ShowsPreview { get => _showsPreview; set { if (Set(ref _showsPreview, value)) _ = LoadPreview(); } }
    public string PreviewText { get; private set; } = "";
    /// <summary>The file with the picture, or empty.</summary>
    public string PreviewImage { get; private set; } = "";
    public string PreviewNote { get; private set; } = "";
    public bool IsPreviewHidden => _selected is { IsHidden: true };
    public bool IsPreviewCut { get; private set; }

    internal async Task LoadPreview()
    {
        var (c, text, all) = (_selected, "", true);
        if (!_showsPreview) return;
        if (c is { IsHidden: false, IsImage: false }) (text, all) = await Beginning(c.File, MostShown);
        if (c != _selected) return;
        PreviewText = text;
        PreviewImage = c is { IsHidden: false, IsImage: true } ? c.File : "";
        IsPreviewCut = !all;
        // How long a password is stays hidden, too.
        PreviewNote = c is null ? "" : c.IsHidden ? c.Note : $"{c.Note}\n{(c.IsImage || !all ? Texts.Size(c.Size) : Texts.Characters(new System.Globalization.StringInfo(text).LengthInTextElements))}";
        foreach (var n in new[] { nameof(PreviewText), nameof(PreviewImage), nameof(PreviewNote), nameof(IsPreviewHidden), nameof(IsPreviewCut) }) Raise(n);
    }

    /// <summary>The first characters of a text.</summary>
    internal static async Task<(string Text, bool IsAll)> Beginning(string file, int most)
    {
        try
        {
            await using var f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, FileOptions.Asynchronous);
            var bytes = new byte[Math.Min(f.Length, most * 4L)];
            var n = await f.ReadAtLeastAsync(bytes, bytes.Length, throwOnEndOfStream: false);
            // A cut in the middle of a character isn't one.
            var text = Encoding.UTF8.GetString(bytes, 0, n);
            if (n < f.Length) text = text.TrimEnd('\ufffd');
            var cut = text.Length > most ? char.IsHighSurrogate(text[most - 1]) ? most - 1 : most : text.Length;
            return (text[..cut], n == f.Length && cut == text.Length);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return ("", true); }
    }
}

/// <summary>A clip in the list.</summary>
public sealed class ClipRow(RecentModel recent, string id) : Observable
{
    RecentClip _clip = new(id, "text");
    bool _hides, _isRevealed, _isSelected, _isCopied;
    string _note = "", _revealed = "";
    int _number;

    public string Id => id;
    public string File => _clip.File;
    public long Size => _clip.Size;
    public bool IsImage => _clip.Kind == "image";
    public bool IsPinned => _clip.Pinned;
    /// <summary>Marked as one, and secrets are hidden.</summary>
    public bool IsSecret => _clip.Secret && _hides;
    public bool IsHidden => IsSecret && !_isRevealed;
    /// <summary>The picture itself, as a small one; otherwise a sign.</summary>
    public string Thumbnail => IsImage && !IsHidden ? File : "";
    /// <summary>In Segoe Fluent Icons: a key, a picture, a link or a text.</summary>
    public string Glyph => _clip.Secret ? "\uE8D7" : _clip.Kind switch { "image" => "\uE91B", "url" => "\uE71B", _ => "\uE8E4" };
    public bool HasGlyph => Thumbnail.Length == 0;

    public string Title
    {
        get
        {
            if (IsHidden) return Texts.Hidden;
            if (IsImage) return Texts.ImageOf(Texts.Size(Size));
            var t = _clip.Excerpt ?? (IsSecret ? _revealed : _clip.Preview);
            if (_clip.Kind == "url" && t.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) t = t[8..];
            return t.Length > 0 ? t : Texts.BlankText;
        }
    }

    /// <summary>Where from or where to, and when.</summary>
    public string Note => _note;
    /// <summary>For Narrator.</summary>
    public string Name => $"{Title}, {Note}{(IsPinned ? $", {Texts.Pinned}" : "")}";

    public Uri? Link => _clip.Kind == "url" && !IsHidden ? LinkOf(IsSecret ? _revealed : _clip.Preview) : null;
    /// <summary>Only for the browser: other kinds would start programs.</summary>
    internal static Uri? LinkOf(string text) => Uri.TryCreate(text.Trim(), UriKind.Absolute, out var u) && u.Scheme is "http" or "https" ? u : null;
    public bool CanOpen => Link is not null;
    public string PinText => IsPinned ? Texts.Unpin : Texts.Pin;
    public string RevealText => _isRevealed ? Texts.HideSecret : Texts.ShowSecret;
    public string TakeText => recent.IsPanel ? Texts.PasteIt : Texts.CopyAgain;
    public bool IsPanel => recent.IsPanel;
    /// <summary>Of text; in the panel all rows are of one height.</summary>
    public int Lines => IsPanel ? 1 : 2;
    public string PinTip => IsPanel ? Texts.WithKeys(PinText, "Ctrl+P") : PinText;
    public string DeleteTip => IsPanel ? Texts.WithKeys(Texts.Delete, "Ctrl+Delete") : Texts.Delete;

    /// <summary>1 to 9: Ctrl and this number take it. 0: none.</summary>
    public int Number { get => _number; internal set { if (Set(ref _number, value)) { Raise(nameof(Keys)); Raise(nameof(ShowsKeys)); } } }
    public string Keys => $"Ctrl+{_number}";
    public bool ShowsKeys => IsPanel && _number > 0 && !_isSelected;
    public bool IsSelected { get => _isSelected; internal set { if (Set(ref _isSelected, value)) { Raise(nameof(ShowsActions)); Raise(nameof(ShowsKeys)); } } }
    /// <summary>In the panel only the selected clip has them: the keys act on that one.</summary>
    public bool ShowsActions => !IsPanel || _isSelected;
    /// <summary>For a moment after a click in the page.</summary>
    public bool IsCopied { get => _isCopied; internal set => Set(ref _isCopied, value); }

    internal void Update(RecentClip clip, bool hides, long now)
    {
        var note = At(clip, now);
        if (clip == _clip && hides == _hides && note == _note) return;
        (_clip, _hides, _note) = (clip, hides, note);
        Raise("");
    }

    internal void Tick(long now) => Update(_clip, _hides, now);
    /// <summary>What was revealed is hidden again.</summary>
    internal void Reset() { (_isRevealed, _revealed) = (false, ""); IsSelected = false; Raise(""); }

    static string At(RecentClip c, long now)
    {
        var when = Texts.When(c.At, now);
        return c.Peer is not { } peer ? when : c.Sent ? Texts.ToAt(peer, when) : Texts.FromAt(peer, when);
    }

    public async void Take() => await recent.Take(this, paste: true);
    public async void CopyOnly() => await recent.Take(this, paste: false);
    public async void Pin() => await recent.Pin(this);
    public async void Delete() => await recent.Delete(this);
    public async void Open() => await recent.Open(this);
    public async void Reveal() => await SetRevealed(!_isRevealed);

    internal async Task SetRevealed(bool on)
    {
        if (on && !IsImage) _revealed = string.Join(' ', (await RecentModel.Beginning(File, 400)).Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        _isRevealed = on;
        Raise("");
        if (IsSelected) await recent.LoadPreview();
    }
}
