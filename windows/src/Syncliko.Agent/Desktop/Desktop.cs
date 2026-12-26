using System.Text;
using System.Threading.Channels;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>The part of Windows that <see cref="Desktop"/> uses. What the user does comes back through its methods, from any thread.</summary>
interface IDesktop
{
    void Put(Put p);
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
    readonly Node _node;
    readonly IDesktop _windows;
    readonly IDecoder _decoder;
    readonly Echo _echo = new(Clock.Running);
    readonly Channel<Func<Task>> _work = Channel.CreateUnbounded<Func<Task>>(new() { SingleReader = true });
    readonly Subscription _events;
    readonly Task _running;
    /// <summary>What the buttons of a notification do, by its id. The oldest go first: Windows keeps notifications for days.</summary>
    readonly List<(string Id, Func<string, Task> Pressed)> _waiting = [];
    int _notes;

    public Desktop(Node node, IDesktop windows, IDecoder decoder)
    {
        (_node, _windows, _decoder) = (node, windows, decoder);
        _events = node.Subscribe();
        _running = Task.WhenAll(Follow(), Work());
        _work.Writer.TryWrite(Look);
    }

    // ---- what the user does

    public void Copied(Raw raw) => Post(() => Send(raw));
    public void Pressed(string id, string key) => Post(() => Answer(id, key));
    public void Newer(string version) => Post(() => Say(Words.Newer(version), Words.NewerBody, pressed: If("open", () => _windows.OpenPage(Syncliko.Client.Updates.PageOf(version))), buttons: new Button("open", Words.ShowPage)));
    public void Pause(bool on) => _node.SetMode(on ? Mode.Paused : Mode.Auto);

    void Post(Func<Task> work) => _work.Writer.TryWrite(work);
    void Post(Action work) => Post(() => { work(); return Task.CompletedTask; });

    async Task Follow()
    {
        await foreach (var e in _events.All().ConfigureAwait(false)) Post(() => On(e));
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

    async Task Send(Raw raw)
    {
        if (Board.Take(raw) is not { } c) return;
        switch (_echo.Check(c))
        {
            case Verdict.New: await _node.CopyAsync(c.Kind == "image" ? Clip.OfImage(c.Mime, c.Data, c.IsSecret) : Clip.OfText(Encoding.UTF8.GetString(c.Data), c.IsSecret)).ConfigureAwait(false); break;
            case Verdict.Storm: Say(Words.Storm, Words.StormBody); break;
        }
    }

    void Put(Clip clip, long until)
    {
        var put = Board.ToPut(clip, _decoder, until, out var echoes);
        foreach (var (kind, data) in echoes) _echo.Received(kind, data);
        if (put is not null) _windows.Put(put);
    }

    async Task Look()
    {
        var s = await _node.StatusAsync().ConfigureAwait(false);
        _windows.ShowState(s.IsPaused, s.Devices.Count(d => d.IsConnected));
    }

    // ---- notifications

    void Say(string title, string body, bool stays = false, Func<string, Task>? pressed = null, params Button[] buttons)
    {
        var id = $"n{++_notes}";
        if (pressed is not null)
        {
            _waiting.Add((id, pressed));
            if (_waiting.Count > 64) _waiting.RemoveAt(0);
        }
        _windows.Show(new Note(id, title, body, buttons, stays));
    }

    async Task Answer(string id, string key)
    {
        // Beside the buttons, or from before the last start.
        if (key.Length == 0 || _waiting.FindIndex(w => w.Id == id) is not (>= 0 and var i)) { _windows.OpenWindow(false); return; }
        var pressed = _waiting[i].Pressed;
        _waiting.RemoveAt(i);
        await pressed(key).ConfigureAwait(false);
    }

    static Func<string, Task> If(string key, Action act, Action? otherwise = null) => pressed => { if (pressed == key) act(); else otherwise?.Invoke(); return Task.CompletedTask; };

    async Task On(Event e)
    {
        switch (e)
        {
            case Event.Changed: await Look().ConfigureAwait(false); break;
            case Event.Received { Apply: true } r:
                // A clip sent on request may be older; it still has a moment to get there.
                Put(r.Clip, Clock.Running() + Math.Max(5_000, Protocol.FreshMs - (long)Math.Min(r.Clip.Header.Age, long.MaxValue)));
                break;
            case Event.Offered o:
                Say(Words.CopiedOn(o.From), Preview(o.Clip), pressed: If("take", () => Put(o.Clip, Clock.Running() + Protocol.FreshMs)), buttons: new Button("take", Words.Take));
                break;
            case Event.Asked a:
                Say(Words.Asks(a.Name), Words.AsksBody, true, If("give", () => _node.Give(a.Key, true), () => _node.Give(a.Key, false)), new Button("give", Words.Give), new Button("no", Words.No));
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
                Say(Words.ServerFile, t.Name, true, If("yes", () => _node.AllowFile(t.Id), () => _node.CancelFile(t.Id)), new Button("yes", Words.Accept), new Button("no", Words.No));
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
