using System.Runtime.InteropServices;
using Syncliko.Network;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Memory;

namespace Syncliko.Agent;

/// <summary>The clipboard of this session. On a thread of its own: reading waits for the program that copied, and that one may take its time. What is read and
/// written is decided in <see cref="Board"/>.</summary>
sealed unsafe class ClipboardWindow : MessageWindow
{
    const nuint Settle = 1, Retry = 2;
    /// <summary>More isn't even looked at: a picture of 64 million pixels, and then some.</summary>
    const ulong Most = 300 * 1_048_576;

    readonly Action<Raw, LocalCopy, long> _copied;
    readonly Func<LocalCopy> _copying;
    readonly Action<LocalCopy> _failed;
    readonly Waiting _waiting = new(Clock.Running);
    int _attempts;
    /// <summary>A program has copied something that isn't read yet.</summary>
    bool _isSettling;
    /// <summary>The place in the order of what isn't read yet.</summary>
    LocalCopy? _copy;
    long _changes;

    /// <param name="copied">What programs copy from now on, with the place it got from `copying` and the number of the change. The answer goes to <see cref="Judge"/>.</param>
    /// <param name="copying">A program has copied something that isn't read yet.</param>
    /// <param name="failed">That couldn't be read.</param>
    public ClipboardWindow(Action<Raw, LocalCopy, long> copied, Func<LocalCopy>? copying = null, Action<LocalCopy>? failed = null)
    {
        (_copied, _copying, _failed) = (copied, copying ?? (() => new LocalCopy()), failed ?? (_ => { }));
        Open("Syncliko.Clipboard", forMessagesOnly: true);
    }

    /// <summary>How often other programs have changed the clipboard.</summary>
    public long Changes => Volatile.Read(ref _changes);

    public void Put(Put p) => Post(() =>
    {
        // Something was copied here since. If that turns out to be nothing new, this one gets its turn after all.
        if (p.After < _changes && _lastCopy > p.After) { p.Written?.TrySetResult(false); return; }
        // Something was copied here before it, a moment ago. Writing now would destroy that before anybody has read it.
        if (_isSettling && p.After >= _changes) { PInvoke.KillTimer(Window, Settle); Read(); }
        if (p.After >= _changes) _waiting.IsUnsure = false;
        _waiting.Add(p);
        Write();
    });

    /// <summary>The number of the last change that was a new copy.</summary>
    long _lastCopy;

    /// <summary>What the change of this number was: a new copy, or an echo of what we had before.</summary>
    public void Judge(long change, bool isCopy) => Post(() =>
    {
        if (isCopy) { _lastCopy = Math.Max(_lastCopy, change); _waiting.Copied(change); }
        if (change < _changes) return; // the last word is still to come
        _waiting.IsUnsure = false;
        Write();
    });
    public void SetLocked(bool locked) => Post(() => { _waiting.IsLocked = locked; if (!locked) Write(); });

    protected override void Opened()
    {
        if (!PInvoke.AddClipboardFormatListener(Window)) throw new System.ComponentModel.Win32Exception();
    }

    protected override nint? On(uint message, nuint w, nint l)
    {
        switch (message)
        {
            case PInvoke.WM_CLIPBOARDUPDATE:
                if (IsOurs) return 0;
                // One copy may be several changes, and only the place of the last one counts.
                if (_isSettling && _copy is { } before) _failed(before);
                _copy = _copying();
                Volatile.Write(ref _changes, _changes + 1); // only now: whoever sees the number can rely on the place
                _waiting.IsUnsure = true; // probably newer than what still waits
                (_attempts, _isSettling) = (0, true);
                // Programs change it several times in a row, and bridges to other clipboards rewrite it at once.
                PInvoke.SetTimer(Window, Settle, 300, null);
                return 0;
            case PInvoke.WM_TIMER when w == Settle:
                PInvoke.KillTimer(Window, Settle);
                Read();
                return 0;
            case PInvoke.WM_TIMER when w == Retry:
                PInvoke.KillTimer(Window, Retry);
                Write();
                return 0;
        }
        return null;
    }

    /// <summary>What is on the clipboard is still what we wrote. A number of our last change wouldn't do: between closing the clipboard and asking for the number another
    /// program can copy, and that copy would pass for ours.</summary>
    bool IsOurs => PInvoke.GetClipboardOwner() == Window;

    /// <summary>Only one program at a time can have it open.</summary>
    bool TryOpen()
    {
        for (var i = 0; i < 5; i++)
        {
            if (PInvoke.OpenClipboard(Window)) return true;
            Thread.Sleep(10);
        }
        return false;
    }

    void Read()
    {
        if (!TryOpen())
        {
            if (++_attempts < 10) PInvoke.SetTimer(Window, Settle, 200, null); else Nothing(isCopy: false);
            return;
        }
        Raw raw;
        try
        {
            if (IsOurs) { Nothing(isCopy: false); return; }
            var all = Formats();
            // Files, for example: not for us, but not to be replaced by something older either.
            if (Board.IsOwn(all) || Board.Choose(all) is not { } format) { Nothing(isCopy: true); return; }
            if (Get(format) is not { Length: > 0 } data) { Nothing(isCopy: false); return; }
            raw = new Raw(format, data, Board.IsSecret(all, Get));
        }
        finally { PInvoke.CloseClipboard(); }
        _isSettling = false;
        _copied(raw, _copy!, _changes);
    }

    /// <summary>There is nothing to send.</summary>
    /// <param name="isCopy">Somebody copied it all the same.</param>
    void Nothing(bool isCopy)
    {
        _isSettling = false;
        if (!isCopy && _copy is { } c) _failed(c);
        Judge(_changes, isCopy);
    }

    static List<Format> Formats()
    {
        var all = new List<Format>();
        Span<char> name = stackalloc char[256];
        for (uint id = 0; (id = PInvoke.EnumClipboardFormats(id)) != 0;)
        {
            // Below this are those of Windows and private ones; neither has a name.
            var length = id >= 0xc000 ? PInvoke.GetClipboardFormatName(id, name) : 0;
            all.Add(new Format(id, length > 0 ? name[..length].ToString() : ""));
        }
        return all;
    }

    static byte[]? Get(Format f)
    {
        var memory = (HGLOBAL)(nint)PInvoke.GetClipboardData(f.Id);
        if (memory.IsNull) return null;
        var size = PInvoke.GlobalSize(memory);
        if (size == 0 || size > Most) return null;
        var from = PInvoke.GlobalLock(memory);
        if (from is null) return null;
        try { return new ReadOnlySpan<byte>(from, (int)size).ToArray(); }
        finally { PInvoke.GlobalUnlock(memory); }
    }

    void Write()
    {
        if (_waiting.Due() is not { } p) return;
        if (TryOpen())
        {
            var isThere = false;
            try
            {
                if (PInvoke.EmptyClipboard()) isThere = p.Formats.Select(f => Set(f.Format, f.Data)).ToList()[0]; // the best one counts
            }
            finally { PInvoke.CloseClipboard(); }
            if (isThere) { _waiting.Done(true); return; }
        }
        PInvoke.SetTimer(Window, Retry, 250, null);
    }

    internal static bool Set(Format f, byte[] data)
    {
        var id = f.Name.Length > 0 ? PInvoke.RegisterClipboardFormat(f.Name) : f.Id;
        var memory = PInvoke.GlobalAlloc(GLOBAL_ALLOC_FLAGS.GMEM_MOVEABLE, (nuint)data.Length);
        if (id == 0 || memory.IsNull) return false;
        var to = PInvoke.GlobalLock(memory);
        if (to is not null)
        {
            data.CopyTo(new Span<byte>(to, data.Length));
            PInvoke.GlobalUnlock(memory);
            if (!PInvoke.SetClipboardData(id, (HANDLE)(nint)memory).IsNull) return true; // now it belongs to Windows
        }
        PInvoke.GlobalFree(memory);
        return false;
    }
}
