using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Syncliko.Network;

namespace Syncliko.Agent;

sealed record Options(bool Headless = false, int? Port = null, string? Name = null, bool Discover = true);

/// <summary>What the service needs of the system. Tests bring their own.</summary>
sealed record Machine
{
    public required string Folder { get; init; }
    public required string Received { get; init; }
    public required Func<IIdentity> Identity { get; init; }
    public Func<IDiscovery>? Discovery { get; init; }
    /// <summary>Makes another end of the pipe. `first`: fails if there is one already.</summary>
    public required Func<bool, NamedPipeServerStream> Pipe { get; init; }
    /// <summary>Null: nobody is there.</summary>
    public required Func<Task<Stream?>> Connect { get; init; }
    /// <summary>A file from another device is complete. It still has a temporary name, so nobody can open it before this is through.</summary>
    public Action<string>? Arrived { get; init; }
}

/// <summary>A message for the user with the exit code of the command line.</summary>
sealed class Failure(int code, string message) : Exception(message) { public int Code { get; } = code; }

/// <summary>One device, and the pipe others on this computer talk to it through. The same as linux/crates/cli/src/daemon.rs.</summary>
sealed class Service : IAsyncDisposable
{
    readonly Machine _machine;
    readonly IIdentity _identity;
    readonly IDiscovery? _discovery;
    readonly CancellationTokenSource _stop = new();
    readonly Task _accepting;
    readonly ConcurrentDictionary<Stream, Task> _talks = [];

    public Node Node { get; }

    Service(Machine machine, IIdentity identity, IDiscovery? discovery, Node node, NamedPipeServerStream pipe)
    {
        (_machine, _identity, _discovery, Node) = (machine, identity, discovery, node);
        _accepting = Accept(pipe);
    }

    /// <exception cref="Failure">It runs already.</exception>
    public static async Task<Service> Start(Machine machine, Options options)
    {
        NamedPipeServerStream pipe;
        // Before anything else: two of them must not write the same state.
        try { pipe = machine.Pipe(true); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { throw new Failure(1, "Syncliko is running already"); }
        IIdentity? identity = null;
        try
        {
            identity = machine.Identity();
            var discovery = options.Discover ? machine.Discovery?.Invoke() : null;
            var node = await Node.StartAsync(new NodeOptions
            {
                Folder = machine.Folder, Received = machine.Received, Name = options.Name, Port = options.Port, Headless = options.Headless, Version = Version, Arrived = machine.Arrived,
            }, identity, discovery).ConfigureAwait(false);
            return new Service(machine, identity, discovery, node, pipe);
        }
        catch { identity?.Dispose(); await pipe.DisposeAsync().ConfigureAwait(false); throw; }
    }

    public static string Version { get; } = typeof(Service).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()!.InformationalVersion;

    async Task Accept(NamedPipeServerStream pipe)
    {
        try
        {
            while (true)
            {
                var connected = true;
                try { await pipe.WaitForConnectionAsync(_stop.Token).ConfigureAwait(false); }
                catch (IOException) { connected = false; } // whoever came has gone again
                // The next end is there before this one can go, so the name stays ours.
                var old = pipe;
                pipe = await Another().ConfigureAwait(false);
                if (connected) _talks[old] = Talk(old);
                else await old.DisposeAsync().ConfigureAwait(false);
            }
        }
        catch (OperationCanceledException) { } // stopped
        finally { await pipe.DisposeAsync().ConfigureAwait(false); }
    }

    async Task<NamedPipeServerStream> Another()
    {
        while (true)
        {
            try { return _machine.Pipe(false); }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { await Task.Delay(200, _stop.Token).ConfigureAwait(false); }
        }
    }

    async Task Talk(Stream stream)
    {
        await Task.Yield();
        await using (var talk = new Conversation(this, new Lines(stream)))
        {
            try { await talk.Run().ConfigureAwait(false); }
            catch (Exception e) when (e is IOException or ObjectDisposedException) { } // it has gone
        }
        _talks.TryRemove(stream, out _);
    }

    /// <summary>Says goodbye to the other devices and stops.</summary>
    public async ValueTask DisposeAsync()
    {
        if (_stop.IsCancellationRequested) return;
        await _stop.CancelAsync().ConfigureAwait(false);
        await Node.DisposeAsync().ConfigureAwait(false);
        await _accepting.ConfigureAwait(false);
        // Whoever waits for an answer hears "stopped"; the others are cut off. While one of them is there, the name of the pipe stays taken.
        var talks = Task.WhenAll(_talks.Values);
        await Task.WhenAny(talks, Task.Delay(200)).ConfigureAwait(false);
        foreach (var s in _talks.Keys) await s.DisposeAsync().ConfigureAwait(false);
        await Task.WhenAny(talks, Task.Delay(1_000)).ConfigureAwait(false);
        _identity.Dispose();
    }

    // ---- what others see

    static DeviceInfo Info(Device d) => new(d.Key.ToString(), d.Name, d.Os, d.IsOff ? "off" : d.Link switch { Link.Connected => "connected", Link.Overlay => "overlay", Link.Paused => "paused", _ => "away" },
        d.IsLimited, d.Seen, !d.IsOff, d.IsInformed, [.. d.Nets.Select(n => n.ToString())], d.AddedBy);

    static Answer.Clip Info(Clip c, string from, bool apply) => new(c.Header.Id, c.Header.Kind, c.Header.Mime, c.Header.Sensitive, c.Header.CreatedAt, from, c.Content, apply);

    internal static Answer Describe(Event e) => e switch
    {
        Event.Changed => new Answer.Changed(),
        Event.Compare c => new Answer.Compare(c.Digits, c.Name, c.Os, c.Devices, c.Adds, c.IsLimited),
        Event.Paired p => new Answer.Done(p.Name),
        Event.PairingFailed f => new Answer.Failed(f.Error.Text(), "pairing"),
        Event.Joined j => new Answer.Joined(j.Name, j.By),
        Event.Removed r => new Answer.Removed(r.By),
        Event.Received r => Info(r.Clip, r.From, r.Apply),
        Event.Offered { Clip: { Header: var h } c } o => new Answer.Offered(h.Id, h.Kind, h.Mime, h.Sensitive, h.CreatedAt, o.From, c.Content),
        Event.Delivered d => new Answer.Delivered(d.Id, d.To),
        Event.Asked a => new Answer.Asked(a.Key.ToString(), a.Name),
        Event.File { Transfer: var t } => new Answer.File(t.Id, t.Peer.ToString(), t.Name, t.Size, t.Bytes, t.Sending, t.State.ToString().ToLowerInvariant(), t.Path, t.Error),
        Event.WrongClock w => new Answer.Notice($"The clocks of this device and {w.Name} are {Math.Abs(w.By) / 60_000} min apart. After a break an older copy may win."),
        Event.Cloned c => new Answer.Notice($"Two machines use the key of {c.Name}. Remove it and pair both again."),
        Event.Problem p => new Answer.Notice(p.Message),
        _ => new Answer.Notice(e.ToString()),
    };

    /// <summary>A device by its key, the beginning of it, or its name.</summary>
    /// <exception cref="Failure">None, or several.</exception>
    public static DeviceInfo Find(IReadOnlyList<DeviceInfo> all, string wanted)
    {
        if (all.FirstOrDefault(d => d.Key == wanted) is { } byKey) return byKey;
        var some = all.Where(d => d.Name.Equals(wanted, StringComparison.CurrentCultureIgnoreCase)).ToList();
        if (some.Count == 0) some = [.. all.Where(d => d.Name.Contains(wanted, StringComparison.CurrentCultureIgnoreCase) || wanted.Length >= 4 && d.Key.StartsWith(wanted, StringComparison.Ordinal))];
        return some switch
        {
            [var d] => d,
            [] => throw new Failure(3, $"no device called “{wanted}”"),
            _ => throw new Failure(3, $"several devices match “{wanted}”; use the key from `syncliko devices --json`"),
        };
    }

    /// <summary>Somebody at the other end of the pipe.</summary>
    sealed class Conversation(Service service, Lines lines) : IAsyncDisposable
    {
        readonly Node _node = service.Node;

        public ValueTask DisposeAsync() => lines.DisposeAsync();

        Task Say(Answer a) => lines.Say(a.ToLine());

        public async Task Run()
        {
            while (await lines.Next().ConfigureAwait(false) is { } line)
            {
                Answer? answer;
                // From before the command, so that nothing it causes is missed.
                using var events = _node.Subscribe();
                try { answer = await Do(Request.Parse(line), events).ConfigureAwait(false); }
                catch (JsonException e) { answer = new Answer.Failed(e.Message, "badRequest"); }
                catch (Failure e) { answer = new Answer.Failed(e.Message, "noDevice"); }
                catch (ObjectDisposedException) { answer = new Answer.Failed("stopped", "stopped"); }
                if (answer is null) return;
                await Say(answer).ConfigureAwait(false);
            }
        }

        static Answer Done(string? error) => error is null ? new Answer.Ok() : new Answer.Failed(error, "refused");

        async Task<Key> Resolve(string wanted)
        {
            if (Key.Parse(wanted) is { } k) return k;
            var s = await _node.StatusAsync().ConfigureAwait(false);
            return Key.Parse(Find([.. s.Devices.Concat(s.Orphans).Select(Info)], wanted).Key)!.Value;
        }

        async Task<List<Key>> Resolve(IReadOnlyList<string>? wanted)
        {
            var keys = new List<Key>();
            foreach (var w in wanted ?? []) keys.Add(await Resolve(w).ConfigureAwait(false));
            return keys;
        }

        /// <summary>Null: the conversation is over.</summary>
        async Task<Answer?> Do(Request request, Subscription events)
        {
            switch (request)
            {
                case Request.Status:
                {
                    var s = await _node.StatusAsync().ConfigureAwait(false);
                    return new Answer.Status(s.Key.ToString(), s.Name, s.Port, s.IsPaused, s.IsLimited, [.. s.Nets.Select(n => n.ToString())], [.. s.Devices.Select(Info)], [.. s.Orphans.Select(Info)]);
                }
                case Request.Pair r:
                {
                    var (invite, error) = await _node.OpenPairingAsync(r.Nearby).ConfigureAwait(false);
                    if (invite is null) return new Answer.Failed(error!.Value.Text(), "pairing");
                    await Say(new Answer.Invite(r.Nearby ? "" : invite.Url)).ConfigureAwait(false);
                    return await Follow(events, r.Limited, invite).ConfigureAwait(false);
                }
                case Request.Join r:
                    if (r.Invite is { } text) _node.Join(text);
                    else if (Key.Parse(r.Key) is { } nearby) _node.Join(nearby);
                    else return new Answer.Failed(PairError.BadInvite.Text(), "pairing");
                    return await Follow(events, r.Limited, null).ConfigureAwait(false);
                case Request.Answer: return new Answer.Failed("nothing to answer", "badRequest");
                case Request.FindNearby:
                    (service._discovery as IRefresh)?.Refresh(); // somebody looks at the list now
                    return new Answer.Nearby([.. (await _node.NearbyAsync().ConfigureAwait(false)).Select(d => new[] { d.Key.ToString(), d.Name })]);
                case Request.Remove r: return Done(await _node.RemoveAsync(await Resolve(r.Keys).ConfigureAwait(false)).ConfigureAwait(false));
                case Request.Adopt r: return Done(await _node.AdoptAsync(await Resolve(r.Keys).ConfigureAwait(false)).ConfigureAwait(false));
                case Request.Leave: await _node.LeaveAsync().ConfigureAwait(false); break;
                case Request.StartOver: _node.StartOver(); break;
                case Request.Switch r: _node.Switch(await Resolve(r.Key).ConfigureAwait(false), r.On); break;
                case Request.Pause r: _node.SetMode(r.On ? Mode.Paused : Mode.Auto); break;
                case Request.Copy r:
                {
                    var only = await Resolve(r.To).ConfigureAwait(false);
                    var clip = r.Mime?.StartsWith("image/", StringComparison.Ordinal) == true ? Clip.OfImage(r.Mime, r.Data, r.Secret) : Pipes.Utf8(r.Data) is { } t ? Clip.OfText(t, r.Secret) : null;
                    if (clip is null) return new Answer.Failed("this is neither text nor a PNG or JPEG image; use `syncliko send` for files", "notText");
                    if (clip.Content.Length > Protocol.MaxClip) return new Answer.Failed("more than 20 MB; use `syncliko send`", "tooLarge");
                    return new Answer.Sent(await _node.CopyAsync(clip, only).ConfigureAwait(false));
                }
                case Request.Paste r: return await Paste(r.Ask, events).ConfigureAwait(false);
                case Request.Give r: _node.Give(await Resolve(r.Key).ConfigureAwait(false), r.Yes); break;
                case Request.Send r:
                {
                    var to = await Resolve(r.To).ConfigureAwait(false);
                    return File.Exists(r.Path) ? new Answer.Transfer(await _node.SendFileAsync(to, r.Path).ConfigureAwait(false)) : new Answer.Failed("no such file", "noFile");
                }
                case Request.AllowFile r: _node.AllowFile(r.Id); break;
                case Request.CancelFile r: _node.CancelFile(r.Id); break;
                case Request.Watch:
                    await Say(new Answer.Ok()).ConfigureAwait(false);
                    // Anything the other side says now ends it, going away above all.
                    while (await Comes(events).ConfigureAwait(false))
                        while (events.Reader.TryRead(out var e)) await Say(Describe(e)).ConfigureAwait(false);
                    return null;
            }
            return new Answer.Ok();
        }

        /// <summary>Waits for an event. False: the other side spoke first, or the service stops.</summary>
        async Task<bool> Comes(Subscription events)
        {
            var more = events.Reader.WaitToReadAsync().AsTask();
            return await Task.WhenAny(more, lines.Coming).ConfigureAwait(false) == more && await more.ConfigureAwait(false);
        }

        async Task<Answer> Paste(bool ask, Subscription events)
        {
            var s = await _node.StatusAsync().ConfigureAwait(false);
            if (!ask && !s.IsLimited && await _node.CurrentAsync().ConfigureAwait(false) is { } c)
                return Info(c, s.Devices.FirstOrDefault(d => d.Key.ToString() == c.Header.Origin)?.Name ?? s.Name, false);
            if (!await _node.AskAsync().ConfigureAwait(false)) return new Answer.Failed("none of your devices is connected", "nobody");
            // On a limited device somebody has to tap "Give".
            using var time = new CancellationTokenSource(TimeSpan.FromSeconds(s.IsLimited ? 60 : 10));
            try
            {
                await foreach (var e in events.All(time.Token).ConfigureAwait(false))
                {
                    if (e is Event.Received r) return Info(r.Clip, r.From, false);
                    if (e is Event.Problem p) return new Answer.Failed(p.Message, "declined");
                }
                return new Answer.Failed("stopped", "stopped");
            }
            catch (OperationCanceledException) { return new Answer.Failed("nobody gave the clipboard", "noAnswer"); }
        }

        /// <summary>Passes on how a pairing goes, and the user's answer.</summary>
        async Task<Answer?> Follow(Subscription events, bool? limited, Invite? invite)
        {
            while (true)
            {
                if (await Comes(events).ConfigureAwait(false))
                {
                    while (events.Reader.TryRead(out var e))
                    {
                        // What it will be, not what it asked for: a full device gets everything, passwords included.
                        if (e is Event.Compare c) await Say(Describe(c.Adds ? c with { IsLimited = limited ?? c.IsLimited } : c)).ConfigureAwait(false);
                        else if (e is Event.Paired or Event.PairingFailed) return Describe(e);
                    }
                    continue;
                }
                if (events.Reader.Completion.IsCompleted) return new Answer.Failed("stopped", "stopped");
                Request? said = null;
                var line = await lines.Next().ConfigureAwait(false);
                try { if (line is not null) said = Request.Parse(line); }
                catch (JsonException e) { await Say(new Answer.Failed(e.Message, "badRequest")).ConfigureAwait(false); continue; }
                if (said is Request.Answer a) { _node.Answer(a.Yes, limited); continue; }
                // Whoever asked has gone, and its code with it.
                _node.ClosePairing(invite);
                return null;
            }
        }
    }
}

/// <summary>Discovery that can look again at once.</summary>
interface IRefresh { void Refresh(); }

static class Pipes
{
    static readonly UTF8Encoding Strict = new(false, throwOnInvalidBytes: true);

    public static string? Utf8(byte[] bytes)
    {
        try { return Strict.GetString(bytes); }
        catch (DecoderFallbackException) { return null; }
    }
}
