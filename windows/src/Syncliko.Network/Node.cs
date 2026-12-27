using System.Net;
using System.Net.Sockets;
using System.Threading.Channels;

namespace Syncliko.Network;

public sealed record NodeOptions
{
    /// <summary>Where the networks are kept.</summary>
    public required string Folder { get; init; }
    /// <summary>Where files from other devices go.</summary>
    public required string Received { get; init; }
    /// <summary>Gets the path of each received file when it is complete, before it gets its final name. Must not throw.</summary>
    public Action<string>? Arrived { get; init; }
    /// <summary>Null: the name of the computer.</summary>
    public string? Name { get; init; }
    public string Os { get; init; } = "windows";
    public string Version { get; init; } = "0";
    /// <summary>Joins as a limited device unless the other side chooses otherwise.</summary>
    public bool Headless { get; init; }
    /// <summary>Null: the one from last time, the usual one, or a free one.</summary>
    public int? Port { get; init; }
    /// <summary>Null: all addresses.</summary>
    public IPAddress? Bind { get; init; }
}

public enum Mode
{
    Auto,
    /// <summary>Copies come only when asked for.</summary>
    Ask,
    Paused,
}

public enum Link { Away, Paused, Connected, /** Through Tailscale or the like. */ Overlay }

/// <param name="AddedBy">The name of the device that added it; null for the one that started the network.</param>
/// <param name="Seen">Wall clock in ms, 0: never.</param>
/// <param name="IsOff">Switched off here: nothing goes there or comes from there.</param>
/// <param name="IsInformed">Has compared statements with us since the last change.</param>
public sealed record Device(Key Key, string Name, string Os, bool IsLimited, string? AddedBy, Link Link, long Seen, bool IsOff, IReadOnlyList<Hash> Nets, bool IsInformed)
{
    public bool IsConnected => Link is Link.Connected or Link.Overlay;
}

/// <param name="Orphans">Let in once, now out because the device that added them is.</param>
public sealed record Status(Key Key, string Name, int Port, bool IsPaused, IReadOnlyList<Hash> Nets, bool IsLimited, IReadOnlyList<Device> Devices, IReadOnlyList<Device> Orphans);

/// <summary>A device open for pairing on the local network.</summary>
public sealed record NearbyDevice(Key Key, string Name);

public abstract record Event
{
    Event() { }

    /// <summary>Devices or their state changed.</summary>
    public sealed record Changed : Event;
    /// <summary>Compare `Digits` with the other screen, then <see cref="Node.Answer"/>. `Devices` will share the clipboard; `IsLimited` if it joins as such.</summary>
    /// <param name="Adds">This device adds the other one, not the other way round.</param>
    public sealed record Compare(string Digits, string Name, string Os, int Devices, bool Adds, bool IsLimited) : Event;
    public sealed record Paired(string Name) : Event;
    public sealed record PairingFailed(PairError Error) : Event;
    /// <summary>Somebody else added a device to our network.</summary>
    public sealed record Joined(string Name, string By) : Event;
    /// <summary>This device was removed from a network.</summary>
    public sealed record Removed(string By) : Event;
    /// <param name="Apply">It belongs on the clipboard; otherwise only in Recent.</param>
    public sealed record Received(Clip Clip, string From, bool Apply) : Event;
    /// <summary>From a limited device: show it, don't apply it.</summary>
    public sealed record Offered(Clip Clip, string From) : Event;
    public sealed record Delivered(string Id, string To) : Event;
    /// <summary>A limited device asks for the clipboard: <see cref="Node.Give"/>.</summary>
    public sealed record Asked(Key Key, string Name) : Event;
    public sealed record File(Transfer Transfer) : Event;
    /// <summary>A device's clock is off by this many ms.</summary>
    public sealed record WrongClock(string Name, long By) : Event;
    /// <summary>Two machines use the same key.</summary>
    public sealed record Cloned(string Name) : Event;
    /// <summary>All that <see cref="Node.AskAsync"/> has asked said no. `Why` is one of a few known texts.</summary>
    public sealed record Refused(string Why) : Event;
    public sealed record Problem(string Message) : Event;
    /// <summary>Something that others who listen here should hear of. The node only passes it on, see <see cref="Node.Tell"/>.</summary>
    public sealed record Local(object What) : Event;
}

/// <summary>A copy made here whose content isn't read yet, see <see cref="Node.Copying"/>.</summary>
public sealed class LocalCopy
{
    internal string Id = "";
    internal long At;
    internal ClipOrder.Copy? Before;
    internal object? Held;
}

/// <summary>Events from the moment it was made. Whoever reads too slowly loses the oldest ones.</summary>
public sealed class Subscription : IDisposable
{
    readonly Channel<Event> _events = Channel.CreateBounded<Event>(new BoundedChannelOptions(1024) { FullMode = BoundedChannelFullMode.DropOldest });
    readonly Action<Subscription> _end;
    internal Subscription(Action<Subscription> end) => _end = end;
    internal void Put(Event e) => _events.Writer.TryWrite(e);
    internal void Complete() => _events.Writer.TryComplete();

    /// <summary>Ends when the node stops.</summary>
    public ChannelReader<Event> Reader => _events.Reader;
    public IAsyncEnumerable<Event> All(CancellationToken stop = default) => _events.Reader.ReadAllAsync(stop);
    public void Dispose() { _end(this); Complete(); }
}

/// <summary>A device in its networks: commands in, <see cref="Event"/>s out. All methods may be called on any thread. One loop owns all state;
/// connections, dialling and files report to it.</summary>
public sealed partial class Node : IAsyncDisposable
{
    readonly Channel<Action> _work = Channel.CreateUnbounded<Action>(new() { SingleReader = true });
    readonly List<Subscription> _subscriptions = [];
    readonly CancellationTokenSource _stop = new();
    readonly Socket _listener;
    /// At the usual port, if that was taken when we started.
    Socket? _second;
    int _port;
    Task _loop = Task.CompletedTask;
    bool _stopped;

    public Key Key => _me;
    public int Port => Volatile.Read(ref _port);

    /// <param name="identity">Stays the caller's to dispose, after the node.</param>
    /// <param name="discovery">Null: neither announce this device nor look for others. Disposed with the node.</param>
    /// <exception cref="IOException">No port, or the folder can't be used.</exception>
    public static Task<Node> StartAsync(NodeOptions options, IIdentity identity, IDiscovery? discovery = null) => Task.Run(() =>
    {
        var node = new Node(options, new Store(options.Folder, identity.Key), identity, discovery);
        node.Run();
        return node;
    });

    /// <summary>Subscribe before giving a command whose events matter.</summary>
    public Subscription Subscribe()
    {
        var s = new Subscription(x => { lock (_subscriptions) _subscriptions.Remove(x); });
        lock (_subscriptions)
        {
            if (_stopped) s.Complete();
            else _subscriptions.Add(s);
        }
        return s;
    }

    public Task<Status> StatusAsync() => Ask(Status);

    /// <summary>Opens a pairing window. With `compare` others find this device in their list; else they need the invite.</summary>
    /// <returns>The invite, or why not.</returns>
    public Task<(Invite? Invite, PairError? Error)> OpenPairingAsync(bool compare) => Ask(() => OpenWindow(compare));

    /// <summary>Closes the window of this invite, or, with null, gives up joining.</summary>
    public void ClosePairing(Invite? invite) => Post(() => CloseWindow(invite?.Token));

    /// <summary>Devices whose window is open.</summary>
    public Task<IReadOnlyList<NearbyDevice>> NearbyAsync() => Ask(Nearby);

    /// <summary>Joins with the text of an invite. How it goes comes as events.</summary>
    public void Join(string invite) => Post(() => JoinWith(invite));

    /// <summary>Joins a device from <see cref="NearbyAsync"/>.</summary>
    public void Join(Key nearby) => Post(() => JoinNearby(nearby));

    /// <summary>The user compared the digits. `limited` overrides what the new device asked for.</summary>
    public void Answer(bool yes, bool? limited = null) => Post(() => Answered(yes, limited));

    // These return null, or why it didn't work.

    /// <summary>"These are mine": lets orphans back in.</summary>
    public Task<string?> AdoptAsync(IReadOnlyCollection<Key> keys) => Ask(() => Adopt(keys));
    public Task<string?> RemoveAsync(IReadOnlyCollection<Key> keys) => Ask(() => Remove(new SortedSet<Key>(keys)));
    public Task<string?> LeaveAsync() => Ask(() => Remove(new SortedSet<Key> { _me }));

    /// <summary>Forgets every network. The others have to be paired again.</summary>
    public void StartOver() => Post(ForgetNetworks);

    /// <summary>Switches a device on or off for this one only.</summary>
    public void Switch(Key key, bool on) => Post(() => SwitchDevice(key, on));
    public void SetMode(Mode mode) => Post(() => ChangeMode(mode));

    /// <summary>Something was copied here. It has its place in the order from this moment, so that nothing older wins over it: reading and converting may take a while.
    /// Give it to <see cref="CopyAsync"/> then, or to <see cref="TakeBack"/>.</summary>
    public LocalCopy Copying()
    {
        var c = new LocalCopy();
        Post(() => Reserve(c, NewId()));
        return c;
    }

    /// <summary>It was nothing new: what was current before is so again, unless something else came meanwhile.</summary>
    public void TakeBack(LocalCopy copy) => Post(() => Release(copy));

    /// <summary>Sends a copy made here. With `only` it goes to these devices alone, and what was copied last stays what it was.</summary>
    /// <param name="copy">Its place in the order. If something newer came since, nothing is sent.</param>
    /// <returns>To how many it went, or goes in a moment.</returns>
    public Task<int> CopyAsync(Clip clip, IReadOnlyCollection<Key>? only = null, LocalCopy? copy = null) => Ask(() => Copied(clip, only ?? [], copy));

    /// <summary>Whether nothing newer was copied here or came from elsewhere than the clip of this id. An event about it may be out of date when somebody gets to it.</summary>
    public Task<bool> IsCurrentAsync(string id) => Ask(() => _order.StampOf(id) is not null);

    /// <summary>What was copied last, here or elsewhere.</summary>
    public Task<Clip?> CurrentAsync() => Ask(() => _held?.Clip);

    /// <summary>Asks the others for the clipboard. False if nobody is connected.</summary>
    public Task<bool> AskAsync() => Ask(AskAll);

    /// <summary>The answer to <see cref="Event.Asked"/>.</summary>
    /// <param name="minutes">For so long it needn't ask again.</param>
    public void Give(Key key, bool yes, int minutes = 0) => Post(() =>
    {
        if (!yes) _givenUntil.Remove(key);
        else if (minutes > 0) _givenUntil[key] = Clock.Running() + Math.Min(minutes, 1_440) * 60_000L;
        GiveCurrent(key, yes);
    });

    /// <summary>Tells everybody who listens to the events of this node.</summary>
    public void Tell(object what) => Emit(new Event.Local(what));

    /// <returns>The id of the transfer.</returns>
    /// <param name="id">See <see cref="NewId"/>; null: a new one.</param>
    /// <param name="name">What the other device calls it, if not by its own name.</param>
    /// <param name="shown">What <see cref="Transfer.Path"/> says, if this file stands for something else.</param>
    public async Task<string> SendFileAsync(Key to, string path, string? id = null, string? name = null, string? shown = null)
    {
        id ??= NewId();
        // Not in the loop: a server that doesn't answer would hold up everything.
        var (whole, size) = await Task.Run(() => { var f = new FileInfo(path); return (f.FullName, f.Exists ? f.Length : (long?)null); }).ConfigureAwait(false);
        await Ask(() => { FilesOf(to).Send(id, whole, name ?? Path.GetFileName(whole), shown ?? whole, size, WireTo(to)); return true; }).ConfigureAwait(false);
        return id;
    }

    /// <summary>For something that is going to be sent.</summary>
    public static string NewId() => Crypto.B64(Crypto.Random(16));

    public void CancelFile(string id) => Post(() => { foreach (var (k, f) in _files.ToList()) f.Cancel(id, WireTo(k)); });
    public void AllowFile(string id) => Post(() => { foreach (var (k, f) in _files.ToList()) f.Allow(id, WireTo(k)); });

    /// <summary>Says goodbye, so that nobody wakes this device by dialling it. Takes 1 s at most.</summary>
    public Task SleepAsync() => SayBye("sleep");

    /// <summary>Says goodbye before the program stops. The others may call again. <see cref="DisposeAsync"/> does it, too.</summary>
    public Task QuitAsync() => SayBye("quit");

    /// <summary>The device woke up or its network changed.</summary>
    public void Wake() => Post(Woke);

    public async ValueTask DisposeAsync()
    {
        if (_stop.IsCancellationRequested) return;
        await QuitAsync().ConfigureAwait(false);
        await _stop.CancelAsync().ConfigureAwait(false);
        _listener.Dispose();
        Volatile.Read(ref _second)?.Dispose();
        _work.Writer.TryComplete();
        await _loop.ConfigureAwait(false);
        foreach (var c in _conns) c.Wire.Close();
        await Task.WhenAny(Task.WhenAll(_files.Values.Select(f => f.Stop())), Task.Delay(1_000)).ConfigureAwait(false);
        _discovery?.Dispose();
        lock (_subscriptions)
        {
            _stopped = true;
            foreach (var s in _subscriptions) s.Complete();
            _subscriptions.Clear();
        }
    }

    // ---- the loop

    static readonly TimeSpan Beat = TimeSpan.FromMilliseconds(500);

    void Run()
    {
        _discovery?.Browse(f => Post(() => Discovered(f)), i => Post(() => { _found.Remove(i); }));
        Announce();
        _loop = Task.Run(async () =>
        {
            await foreach (var work in _work.Reader.ReadAllAsync().ConfigureAwait(false))
            {
                // A mistake in handling one thing must not take the whole service down.
                try { work(); }
                catch (Exception e) { Emit(new Event.Problem(e.Message)); }
            }
        });
        _ = Task.Run(() => Listen(_listener));
        if (_wanted is not 0 && _wanted != Port) _ = Task.Run(GetUsualPort);
        _ = Task.Run(async () =>
        {
            var last = Clock.Running();
            while (!_stop.IsCancellationRequested)
            {
                await Task.Delay(Beat).ConfigureAwait(false);
                // Waits for its turn, so that beats don't pile up.
                try
                {
                    await Ask(() =>
                    {
                        var now = Clock.Running();
                        // Nobody told us that we slept, but the clock did.
                        if (now - last > 30_000) Woke();
                        last = now;
                        Tick(now);
                        return true;
                    }).ConfigureAwait(false);
                }
                catch (ObjectDisposedException) when (_stop.IsCancellationRequested) { return; }
                catch (Exception e) { Emit(new Event.Problem(e.Message)); }
            }
        });
    }

    bool Post(Action work) => _work.Writer.TryWrite(work);

    Task<T> Ask<T>(Func<T> question)
    {
        var answer = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        var asked = Post(() =>
        {
            try { answer.SetResult(question()); }
            catch (Exception e) { answer.SetException(e); }
        });
        if (!asked) answer.SetException(new ObjectDisposedException(nameof(Node)));
        return answer.Task;
    }

    void Emit(Event e) { lock (_subscriptions) foreach (var s in _subscriptions) s.Put(e); }

    /// The others remember us by our port, so a free one is only for the time until ours is.
    async Task GetUsualPort()
    {
        while (!_stop.IsCancellationRequested)
        {
            try { await Task.Delay(5_000, _stop.Token).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
            if (TryBind(_options, _wanted) is not { } socket) continue;
            Volatile.Write(ref _second, socket);
            if (_stop.IsCancellationRequested || !Post(() => { Volatile.Write(ref _port, _wanted); Announce(); ShareAddresses(null); })) { socket.Dispose(); return; }
            await Listen(socket).ConfigureAwait(false);
            return;
        }
    }

    static Socket? TryBind(NodeOptions options, int port)
    {
        try { return Bind(options with { Port = port }, null, orAny: false); }
        catch (IOException) { return null; }
    }

    static Socket Bind(NodeOptions options, int? saved, bool orAny = true)
    {
        // A free one if all else fails.
        List<int> ports = options.Port is { } p ? orAny ? [p, 0] : [p] : [.. saved is { } s ? [s] : Array.Empty<int>(), Protocol.DefaultPort, 0];
        List<IPAddress> places = options.Bind is { } b ? [b] : [IPAddress.IPv6Any, IPAddress.Any]; // the first takes IPv4 as well, unless the system has no IPv6
        Exception? last = null;
        // Our last run may still be letting go of its port, and the others remember us by it.
        if (options.Port is null && saved is not null) ports.InsertRange(0, Enumerable.Repeat(saved.Value, 9));
        for (var i = 0; i < ports.Count; i++)
        {
            var port = ports[i];
            foreach (var ip in places)
            {
                Socket? socket = null;
                try
                {
                    socket = new Socket(ip.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
                    // Otherwise another program on Windows could bind the same port and take our calls.
                    if (OperatingSystem.IsWindows()) socket.ExclusiveAddressUse = true;
                    if (ip.Equals(IPAddress.IPv6Any)) socket.DualMode = true;
                    socket.Bind(new IPEndPoint(ip, port));
                    socket.Listen(128);
                    return socket;
                }
                catch (SocketException e) { last = e; socket?.Dispose(); }
            }
            if (i + 1 < ports.Count && ports[i + 1] == port) Thread.Sleep(200);
        }
        throw new IOException("no port to listen on", last);
    }

    /// Connections in the middle of their handshake, the oldest first.
    readonly List<Socket> _unknown = [];
    const int MostUnknown = 32;

    async Task Listen(Socket listener)
    {
        while (!_stop.IsCancellationRequested)
        {
            try
            {
                var socket = await listener.AcceptAsync(_stop.Token).ConfigureAwait(false);
                // Nobody knows yet who they are. If there are too many the oldest makes room, so that silence can't shut anybody out.
                Socket? oldest = null;
                lock (_unknown)
                {
                    _unknown.Add(socket);
                    if (_unknown.Count > MostUnknown) { oldest = _unknown[0]; _unknown.RemoveAt(0); }
                }
                oldest?.Dispose();
                _ = Task.Run(async () =>
                {
                    try
                    {
                        var from = ((IPEndPoint)socket.RemoteEndPoint!).Address;
                        var s = await _tls.AcceptAsync(socket, _stop.Token).ConfigureAwait(false);
                        if (!Post(() => Accepted(s, Addresses.IsOverlay(from)))) s.Dispose();
                    }
                    catch (Exception) { socket.Dispose(); } // a stranger, a scanner, or it changed its mind
                    finally { lock (_unknown) _unknown.Remove(socket); }
                });
            }
            catch (Exception e) when (e is OperationCanceledException or ObjectDisposedException) { return; }
            catch (SocketException) { await Task.Delay(100).ConfigureAwait(false); }
        }
    }

    async Task SayBye(string reason)
    {
        var said = await Ask(() =>
        {
            _quietUntil = Clock.Running() + 60_000;
            foreach (var c in _conns) { c.Wire.Send(new Bye { Reason = reason }); c.Wire.Close(); }
            return Task.WhenAll(_conns.Select(c => c.Wire.Said));
        }).ConfigureAwait(false);
        await Task.WhenAny(said, Task.Delay(1_000)).ConfigureAwait(false);
    }
}
