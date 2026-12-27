using System.Text;
using System.Threading.Channels;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>The part of Windows that <see cref="Desktop"/> uses. What the user does comes back through its methods, from any thread.</summary>
interface IDesktop
{
    void Put(Put p);
    /// <summary>How often programs have changed the clipboard so far.</summary>
    long Changes { get; }
    /// <summary>What the change of this number was: a new copy, or nothing that counts.</summary>
    void Judge(long change, bool isCopy);
    /// <summary>Presses Ctrl+V in the program that has the keyboard. False if Windows wouldn't let that through.</summary>
    Task<bool> Paste();
    /// <summary>Takes these keys for quick paste, instead of those before; empty: none. False if another program has them.</summary>
    Task<bool> TakeShortcut(string keys);
    void Show(Note n);
    void ShowState(bool paused, int connected);
    /// <summary>Opens the window, with `add` at the page for a new device.</summary>
    void OpenWindow(bool add);
    void ShowInFolder(string path);
    /// <summary>In the browser.</summary>
    void OpenPage(Uri page);
}

/// <summary>Connects clipboard, notifications and icon of this session with the network. The same as linux/crates/cli/src/agent.rs, but in one process with the
/// service, so nothing goes through the pipe.</summary>
sealed class Desktop : IAsyncDisposable
{
    readonly Service _service;
    readonly Node _node;
    readonly IDesktop _windows;
    readonly IDecoder _decoder;
    readonly Echo _echo = new(Clock.Running);
    readonly Channel<Func<Task>> _work = Channel.CreateUnbounded<Func<Task>>(new() { SingleReader = true });
    readonly Subscription _events;
    readonly Task _running;
    /// <summary>What the buttons of a notification do, by its id. The oldest go first: Windows keeps notifications for days.</summary>
    readonly List<(string Id, Func<string, Task> Pressed, bool HearsNo)> _waiting = [];
    int _notes;

    public Desktop(Service service, IDesktop windows, IDecoder decoder)
    {
        (_service, _node, _windows, _decoder) = (service, service.Node, windows, decoder);
        _events = _node.Subscribe();
        _running = Task.WhenAll(Follow(), Work());
        _work.Writer.TryWrite(Look);
        service.Desktop = this;
        _ = TakeShortcut();
    }

    /// <summary>Another program has the keys for quick paste.</summary>
    public bool IsShortcutRefused { get; private set; }

    /// <summary>Takes the keys from the settings.</summary>
    public async Task TakeShortcut()
    {
        IsShortcutRefused = !await _windows.TakeShortcut(_service.Recent.Shortcut).ConfigureAwait(false);
        _node.Tell(new Agent.Answer.RecentChanged());
    }

    // ---- what the user does

    /// <summary>A program has changed the clipboard. From now on nothing older wins over it, however long reading takes.</summary>
    public LocalCopy Copying() => _node.Copying();
    /// <summary>It couldn't be read.</summary>
    public void Failed(LocalCopy copy) => _node.TakeBack(copy);
    /// <param name="change">Its number, see <see cref="IDesktop.Changes"/>.</param>
    public void Copied(Raw raw, LocalCopy copy, long change) => Post(() => Send(raw, copy, change));
    public void Pressed(string id, string key) => Post(() => Answer(id, key));
    public void Newer(string version) => Post(() => Say(Words.Newer(version), Words.NewerBody, pressed: If("open", () => _windows.OpenPage(Syncliko.Client.Updates.PageOf(version))), buttons: new Button("open", Words.ShowPage)));
    public void Pause(bool on) => _node.SetMode(on ? Mode.Paused : Mode.Auto);

    void Post(Func<Task> work) => _work.Writer.TryWrite(work);
    void Post(Action work) => Post(() => { work(); return Task.CompletedTask; });

    async Task Follow()
    {
        await foreach (var e in _events.All().ConfigureAwait(false))
        {
            // As it is now, not when its turn comes: a picture before it may take seconds.
            var changes = _windows.Changes;
            Post(() => On(e, changes));
        }
        _work.Writer.TryComplete();
    }

    /// <summary>One thing after the other, off the threads of Windows and the network.</summary>
    async Task Work()
    {
        await foreach (var work in _work.Reader.ReadAllAsync().ConfigureAwait(false))
        {
            try { await work().ConfigureAwait(false); }
            catch (ObjectDisposedException) { } // the node stops
            // A picture too strange to read, or too large, must not end syncing.
            catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
        }
    }

    async Task Send(Raw raw, LocalCopy copy, long change)
    {
        // Too large, or a picture nobody can read: it is on the clipboard all the same.
        if (Board.Take(raw) is not { } c) { _windows.Judge(change, true); return; }
        var verdict = _echo.Check(c);
        _windows.Judge(change, verdict == Verdict.New);
        if (verdict == Verdict.New) await _service.Copy(c.Kind == "image" ? Clip.OfImage(c.Mime, c.Data, c.IsSecret) : Clip.OfText(Encoding.UTF8.GetString(c.Data), c.IsSecret), place: copy, isHere: true).ConfigureAwait(false);
        else _node.TakeBack(copy);
        if (verdict == Verdict.Storm) Say(Words.Storm, Words.StormBody);
    }

    /// <param name="after">How many changes of the clipboard there were when it came.</param>
    async Task Receive(Clip clip, long until, long after)
    {
        var put = Board.ToPut(clip, _decoder, until, out var echoes);
        // Decoding a picture takes a while.
        if (put is null) return;
        // Something newer came, or was copied here. If that turns out to be nothing new, this one gets its turn after all.
        if (!await _node.IsCurrentAsync(clip.Header.Id).ConfigureAwait(false)) after = Math.Min(after, _windows.Changes - 1);
        _echo.Received(echoes, isUnsure: after < _windows.Changes);
        _windows.Put(put with { After = after });
    }

    /// <summary>Somebody chose this one, so it goes on the clipboard whatever is there.</summary>
    public void Put(Clip clip) => _ = PutNow(clip);

    /// <returns>Whether it is there; at the latest after two seconds.</returns>
    public Task<bool> PutNow(Clip clip)
    {
        var written = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Post(() =>
        {
            var put = Board.ToPut(clip, _decoder, Clock.Running() + 5_000, out var echoes);
            if (put is null) { written.TrySetResult(false); return; }
            _echo.Received(echoes);
            _windows.Put(put with { Written = written });
        });
        return Task.WhenAny(written.Task, Task.Delay(2_000)).ContinueWith(t => t.Result == written.Task && written.Task.Result, TaskScheduler.Default);
    }

    /// <summary>Pastes what is on the clipboard now, or says that somebody else has to.</summary>
    public async Task Paste() { if (!await _windows.Paste().ConfigureAwait(false)) Post(() => Say(Words.Copied, Words.PasteYourself)); }

    async Task Look()
    {
        var s = await _node.StatusAsync().ConfigureAwait(false);
        _windows.ShowState(s.IsPaused, s.Devices.Count(d => d.IsConnected));
    }

    // ---- notifications

    /// <param name="hearsNo">`pressed` also hears when it is swept away, with the key <see cref="Toast.Dismissed"/>.</param>
    void Say(string title, string body, bool stays = false, Func<string, Task>? pressed = null, bool hearsNo = false, params Button[] buttons)
    {
        var id = $"n{++_notes}";
        if (pressed is not null)
        {
            _waiting.Add((id, pressed, hearsNo));
            if (_waiting.Count > 64) _waiting.RemoveAt(0);
        }
        _windows.Show(new Note(id, title, body, buttons, stays));
    }

    async Task Answer(string id, string key)
    {
        if (key == Toast.Dismissed && !_waiting.Any(w => w.Id == id && w.HearsNo)) return;
        // Beside the buttons, or from before the last start.
        if (key.Length == 0 || _waiting.FindIndex(w => w.Id == id) is not (>= 0 and var i)) { _windows.OpenWindow(false); return; }
        var pressed = _waiting[i].Pressed;
        _waiting.RemoveAt(i);
        await pressed(key).ConfigureAwait(false);
    }

    static Func<string, Task> If(string key, Action act, Action? otherwise = null) => pressed => { if (pressed == key) act(); else otherwise?.Invoke(); return Task.CompletedTask; };

    /// <summary>From here on like any other copy: to all other devices, and to Recent.</summary>
    Task Take(Clip c) => _service.Copy(c.IsImage ? Clip.OfImage(c.Header.Mime, c.Content, c.Header.Sensitive) : Clip.OfText(c.Text ?? "", c.Header.Sensitive));

    async Task On(Event e, long changes)
    {
        switch (e)
        {
            case Event.Changed: await Look().ConfigureAwait(false); break;
            case Event.Received { Apply: true } r:
                // A clip sent on request may be older; it still has a moment to get there.
                await Receive(r.Clip, Clock.Running() + Math.Max(5_000, Protocol.FreshMs - (long)Math.Min(r.Clip.Header.Age, long.MaxValue)), changes).ConfigureAwait(false);
                break;
            case Event.Offered o:
                Say(Words.CopiedOn(o.From), Preview(o.Clip), pressed: key => key == "take" ? Take(o.Clip) : Task.CompletedTask, buttons: new Button("take", Words.Take));
                break;
            case Event.Asked a:
                Say(Words.Asks(a.Name), Words.AsksBody, true, key => { _node.Give(a.Key, key is "give" or "ten", key == "ten" ? 10 : 0); return Task.CompletedTask; }, true,
                    new Button("give", Words.Give), new Button("ten", Words.TenMinutes), new Button("no", Words.No));
                break;
            case Event.File { Transfer: { Sending: false } t }: On(t); break;
            case Event.Joined j: Say(Words.Joined(j.Name), Words.JoinedBody(j.By)); break;
            case Event.Removed r: Say(Words.Removed, Words.RemovedBody(r.By), stays: true); break;
            case Event.WrongClock w: Say("Syncliko", Words.WrongClock(w.Name, w.By)); break;
            case Event.Cloned c: Say("Syncliko", Words.Cloned(c.Name)); break;
            case Event.Problem p: Say("Syncliko", p.Message); break;
        }
    }

    void On(Transfer t)
    {
        switch (t.State)
        {
            case FileState.Asking:
                Say(Words.ServerFile, t.Name, true, If("yes", () => _node.AllowFile(t.Id), () => _node.CancelFile(t.Id)), false, new Button("yes", Words.Accept), new Button("no", Words.No));
                break;
            case FileState.Done:
                Say(Words.FileReceived, t.Name, pressed: If("open", () => { if (t.Path is { } p) _windows.ShowInFolder(p); }), buttons: new Button("open", Words.ShowInFolder));
                break;
            case FileState.Failed: Say(Words.FileNotReceived, $"{t.Name}: {Words.Why(t.Error)}"); break;
        }
    }

    static string Preview(Clip c)
    {
        if (c.IsImage) return Words.Image;
        if (c.Header.Sensitive) return Words.Secret;
        var text = string.Concat((c.Text ?? "").Where(x => !char.IsControl(x)).Take(200));
        return text.Length > 0 && char.IsHighSurrogate(text[^1]) ? text[..^1] : text;
    }

    public async ValueTask DisposeAsync()
    {
        _events.Dispose();
        await _running.ConfigureAwait(false);
    }
}
