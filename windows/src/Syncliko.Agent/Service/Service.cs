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
    readonly Task _accepting, _following;
    readonly ConcurrentDictionary<Stream, Task> _talks = [];
    readonly Options _options;
    /// <summary>Folders on their way: how to stop packing one, and the zip that goes when it is through.</summary>
    readonly ConcurrentDictionary<string, (CancellationTokenSource Stop, string Zip)> _packed = [];
    readonly string _outgoing;

    public Node Node { get; }
    public Recent Recent { get; }
    public FileList Files { get; }
    /// <summary>Clipboard and notifications, if this service has a desktop.</summary>
    public Desktop? Desktop { get; set; }

    Service(Machine machine, Options options, IIdentity identity, IDiscovery? discovery, Node node, NamedPipeServerStream pipe)
    {
        (_machine, _options, _identity, _discovery, Node) = (machine, options, identity, discovery, node);
        (Recent, Files, _outgoing) = (new Recent(machine.Folder), new FileList(machine.Folder), Path.Combine(machine.Folder, "outgoing"));
        try { if (Directory.Exists(_outgoing)) Directory.Delete(_outgoing, recursive: true); } // left over from last time
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        _following = Follow(node.Subscribe());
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
            return new Service(machine, options, identity, discovery, node, pipe);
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
        foreach (var p in _packed.Values) p.Stop.Cancel();
        await Node.DisposeAsync().ConfigureAwait(false);
        await _accepting.ConfigureAwait(false);
        await _following.ConfigureAwait(false);
        // Whoever waits for an answer hears "stopped"; the others are cut off. While one of them is there, the name of the pipe stays taken.
        var talks = Task.WhenAll(_talks.Values);
        await Task.WhenAny(talks, Task.Delay(200)).ConfigureAwait(false);
        foreach (var s in _talks.Keys) await s.DisposeAsync().ConfigureAwait(false);
        await Task.WhenAny(talks, Task.Delay(1_000)).ConfigureAwait(false);
        _identity.Dispose();
    }

    // ---- what is remembered

    /// <summary>Keeps what the events tell.</summary>
    async Task Follow(Subscription events)
    {
        await foreach (var e in events.All().ConfigureAwait(false))
        {
            try
            {
                switch (e)
                {
                    case Event.Received r: await Remember(r.Clip, Clock.Wall(), sent: false, r.From).ConfigureAwait(false); break;
                    case Event.File { Transfer: var t }:
                        Files.Put(Item(t));
                        if (t.State is FileState.Done or FileState.Failed) Unpack(t.Id);
                        break;
                }
            }
            catch (Exception x) when (x is IOException or UnauthorizedAccessException or ObjectDisposedException) { Console.Error.WriteLine($"syncliko: {x.Message}"); }
        }
    }

    async Task Remember(Clip clip, long at, bool sent, string? peer)
    {
        var s = await Node.StatusAsync().ConfigureAwait(false);
        // A server keeps nothing: it only gets what is meant for a program there.
        if (_options.Headless || s.IsLimited || s.IsPaused || s.Devices.Count == 0) return;
        Recent.Add(clip, at, sent, peer);
        Node.Tell(new Answer.RecentChanged());
    }

    /// <summary>Something was copied here. Goes to all other devices, or to `only` these, and is remembered.</summary>
    /// <param name="place">Since when it is the current one, see <see cref="Node.Copying"/>.</param>
    /// <param name="isHere">It is on the clipboard here already.</param>
    /// <returns>To how many it went.</returns>
    public async Task<int> Copy(Clip clip, IReadOnlyCollection<Key>? only = null, LocalCopy? place = null, bool isHere = false)
    {
        var (isForAll, at) = (only is null or { Count: 0 }, Clock.Wall());
        if (isForAll && !isHere) Desktop?.Put(clip);
        var before = await Node.StatusAsync().ConfigureAwait(false);
        var sent = await Node.CopyAsync(clip, only, place).ConfigureAwait(false);
        var to = string.Join(", ", before.Devices.Where(d => d.IsConnected && !d.IsOff && (isForAll ? !d.IsLimited : only!.Contains(d.Key))).Select(d => d.Name));
        if (isForAll || sent > 0) await Remember(clip, at, sent: true, to.Length > 0 ? to : null).ConfigureAwait(false);
        return sent;
    }

    /// <summary>Copies something from Recent once more. False: it is gone.</summary>
    async Task<bool> Pick(string id, bool paste)
    {
        if (Recent.Read(id) is not var (e, content)) return false;
        var clip = e.Kind == "image" ? Clip.OfImage(e.Mime, content, e.Secret) : Clip.OfText(Encoding.UTF8.GetString(content), e.Secret);
        var written = Desktop?.PutNow(clip);
        await Copy(clip, isHere: true).ConfigureAwait(false);
        if (written is not null && await written.ConfigureAwait(false) && paste) await Desktop!.Paste().ConfigureAwait(false);
        return true;
    }

    /// <summary>Something changed in Recent. What was removed goes for good a little later.</summary>
    void RecentChanged()
    {
        Node.Tell(new Answer.RecentChanged());
        if (Recent.Removed == 0) return;
        _ = Task.Run(async () =>
        {
            await Task.Delay((int)Recent.Undoable + 200, _stop.Token).ConfigureAwait(false);
            if (Recent.Expire()) Node.Tell(new Answer.RecentChanged());
        });
    }

    async Task<Answer> Look(string? search, CancellationToken stop)
    {
        var s = await Node.StatusAsync().ConfigureAwait(false);
        var hides = Recent.Hides;
        // Long texts are read from the disk, and there can be a hundred of them.
        var found = await Task.Run(() => Recent.Search(search ?? "", stop), stop).ConfigureAwait(false);
        var clips = found.Select(f => f.Entry is var e ? new RecentClip(e.Id, e.Kind, e.Mime, e.Secret, e.Size, e.At, e.Sent, e.Pinned, hides && e.Secret ? "" : e.Preview, Recent.FileOf(e), e.Peer, f.Excerpt) : null!);
        return new Answer.Recent([.. clips], Recent.Limit, hides, Recent.Shortcut, Desktop?.IsShortcutRefused == true, Recent.Removed, s.IsPaused, s.Devices.Count == 0);
    }

    // ---- files

    static string StateOf(FileState s) => s.ToString().ToLowerInvariant();

    static FileItem Item(Transfer t) => new()
    {
        Id = t.Id, Peer = t.Peer.ToString(), PeerName = t.PeerName, Name = t.Name, Size = t.Size, Bytes = t.Bytes, Sending = t.Sending, State = StateOf(t.State), Path = t.Path, Error = t.Error, At = t.At,
    };

    static Answer.File Info(FileItem f) => new(f.Id, f.Peer, f.PeerName, f.Name, f.Size, f.Bytes, f.Sending, f.State, f.Path, f.Error, f.At);

    /// <returns>The id of the transfer. A folder is packed first, which may take minutes; that goes on by itself.</returns>
    async Task<string> Send(Key to, string path)
    {
        if (!Directory.Exists(path)) return await Node.SendFileAsync(to, path).ConfigureAwait(false);
        var id = Node.NewId();
        var peer = (await Node.StatusAsync().ConfigureAwait(false)).Devices.FirstOrDefault(d => d.Key == to)?.Name ?? "";
        var item = new FileItem { Id = id, Peer = to.ToString(), PeerName = peer, Name = Folders.NameOf(path), Sending = true, State = "preparing", Path = path, At = Clock.Wall() };
        var stop = new CancellationTokenSource();
        var zip = Path.Combine(_outgoing, Convert.ToHexStringLower(Guid.NewGuid().ToByteArray()) + ".zip");
        _packed[id] = (stop, zip);
        Tell(item);
        _ = Task.Run(async () =>
        {
            try
            {
                PrivateFile.MakeFolder(_outgoing);
                Folders.Zip(path, zip, stop.Token);
                stop.Token.ThrowIfCancellationRequested();
                await Node.SendFileAsync(to, zip, id, item.Name, path).ConfigureAwait(false);
            }
            catch (Exception e)
            {
                Unpack(id);
                Tell(item with { State = "failed", Error = e is OperationCanceledException ? "cancelled" : "the folder can't be packed", At = Clock.Wall() });
            }
        });
        return id;

        void Tell(FileItem f) { Files.Put(f); Node.Tell(Info(f)); }
    }

    /// <summary>The zip has done its work.</summary>
    void Unpack(string id)
    {
        if (!_packed.TryRemove(id, out var p)) return;
        try { File.Delete(p.Zip); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { } // the next start takes it away
    }

    void Cancel(string id)
    {
        if (_packed.TryGetValue(id, out var p)) p.Stop.Cancel();
        Node.CancelFile(id);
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
        Event.File { Transfer: var t } => Info(Item(t)),
        Event.Local { What: Answer a } => a,
        Event.Refused r => new Answer.Notice(r.Why),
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
                catch (Exception e) when (e is ObjectDisposedException or OperationCanceledException) { answer = new Answer.Failed("stopped", "stopped"); }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException) { answer = new Answer.Failed(e.Message); }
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
                case Request.FindFiles: return new Answer.Files([.. service.Files.All.Select(Info)]);
                case Request.ForgetFiles r: service.Files.Forget(r.Ids ?? []); break;
                case Request.Recent r: return await service.Look(r.Search, service._stop.Token).ConfigureAwait(false);
                case Request.Pick r: return await service.Pick(r.Id, r.Pastes).ConfigureAwait(false) ? new Answer.Ok() : new Answer.Failed("it isn't there any more", "gone");
                case Request.Pin r: service.Recent.Pin(r.Id, r.On); service.RecentChanged(); break;
                case Request.Forget r: service.Recent.Forget(r.Ids ?? []); service.RecentChanged(); break;
                case Request.Undo: service.Recent.Undo(); service.RecentChanged(); break;
                case Request.Keep r:
                    if (r.Shortcut is { Length: > 0 } keys && Client.Shortcut.Parse(keys) is null) return new Answer.Failed("no such keys", "badRequest");
                    service.Recent.Change(r.Limit, r.Hides, r.Shortcut);
                    if (r.Shortcut is not null && service.Desktop is { } desktop) await desktop.TakeShortcut().ConfigureAwait(false);
                    service.RecentChanged();
                    break;
                case Request.Pause r: _node.SetMode(r.On ? Mode.Paused : Mode.Auto); break;
                case Request.Copy r:
                {
                    var only = await Resolve(r.To).ConfigureAwait(false);
                    var clip = r.Mime?.StartsWith("image/", StringComparison.Ordinal) == true ? Clip.OfImage(r.Mime, r.Data, r.Secret) : Pipes.Utf8(r.Data) is { } t ? Clip.OfText(t, r.Secret) : null;
                    if (clip is null) return new Answer.Failed("this is neither text nor a PNG or JPEG image; use `syncliko send` for files", "notText");
                    if (clip.Content.Length > Protocol.MaxClip) return new Answer.Failed("more than 20 MB; use `syncliko send`", "tooLarge");
                    return new Answer.Sent(await service.Copy(clip, only, isHere: r.Here).ConfigureAwait(false));
                }
                case Request.Paste r: return await Paste(r.Ask, events).ConfigureAwait(false);
                case Request.Give r: _node.Give(await Resolve(r.Key).ConfigureAwait(false), r.Yes, r.Minutes); break;
                case Request.Send r:
                {
                    var to = await Resolve(r.To).ConfigureAwait(false);
                    return Path.Exists(r.Path) ? new Answer.Transfer(await service.Send(to, r.Path).ConfigureAwait(false)) : new Answer.Failed("no such file", "noFile");
                }
                case Request.AllowFile r: _node.AllowFile(r.Id); break;
                case Request.CancelFile r: service.Cancel(r.Id); break;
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
                    if (e is Event.Refused n) return new Answer.Failed(n.Why, "declined");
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
