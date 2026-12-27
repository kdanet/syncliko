using System.Diagnostics;
using System.Net;
using System.Threading.Channels;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>One of our nodes on localhost with its folder.</summary>
sealed class TestDevice : IAsyncDisposable
{
    public required Node Node { get; set; }
    public required Subscription Events { get; set; }
    public required string Folder { get; init; }
    public required IPAddress? Bind { get; init; }
    public required IIdentity Identity { get; set; }
    readonly List<Event> _seen = [];
    static readonly TimeSpan Patience = TimeSpan.FromSeconds(30);

    public static string NewFolder() => Directory.CreateTempSubdirectory("syncliko-test-").FullName;

    static NodeOptions Options(string folder, string name, bool headless, int? port, IPAddress? bind) => new()
    {
        Folder = Path.Combine(folder, "state"), Received = Path.Combine(folder, "received"), Name = name, Os = "test", Headless = headless, Port = port, Bind = bind,
    };

    public static async Task<TestDevice> Start(string name, bool headless = false, string? folder = null, int? port = 0, IDiscovery? discovery = null, bool everywhere = false)
    {
        folder ??= NewFolder();
        var identity = FileIdentity.Open(Path.Combine(folder, "state"));
        var bind = everywhere ? null : IPAddress.Loopback;
        var node = await Node.StartAsync(Options(folder, name, headless, port, bind), identity, discovery);
        return new TestDevice { Bind = bind, Node = node, Events = node.Subscribe(), Folder = folder, Identity = identity };
    }

    public async Task Restart(string name)
    {
        Node = await Node.StartAsync(Options(Folder, name, false, null, Bind), Identity = FileIdentity.Open(Path.Combine(Folder, "state")));
        Events = Node.Subscribe();
    }

    public async Task Stop() { await Node.DisposeAsync(); Identity.Dispose(); }

    public async ValueTask DisposeAsync()
    {
        await Stop();
        Directory.Delete(Folder, recursive: true);
    }

    /// <summary>The next event of that kind, whatever comes before it.</summary>
    public async Task<T> Wait<T>(string what, Func<T, bool>? right = null) where T : Event
    {
        using var time = new CancellationTokenSource(Patience);
        try
        {
            while (true)
            {
                var e = await Events.Reader.ReadAsync(time.Token);
                _seen.Add(e);
                if (e is T t && (right is null || right(t))) return t;
                if (e is Event.PairingFailed f && typeof(T) == typeof(Event.Compare)) Assert.Fail($"pairing failed: {f.Error}");
                if (e is Event.File { Transfer.State: FileState.Failed } x && typeof(T) == typeof(Event.File)) Assert.Fail($"the file failed: {x.Transfer.Error}");
            }
        }
        catch (Exception e) when (e is OperationCanceledException or ChannelClosedException)
        {
            throw new TimeoutException($"no {what}; last events: {string.Join("; ", _seen.TakeLast(12))}; {Describe(await Node.StatusAsync())}");
        }
    }

    static string Describe(Status s) => string.Join(", ", s.Devices.Select(d => $"{d.Name} {d.Link}"));

    public async Task<Status> Until(string what, Func<Status, bool> right)
    {
        for (var time = Stopwatch.StartNew(); ; await Task.Delay(30))
        {
            var s = await Node.StatusAsync();
            if (right(s)) return s;
            if (time.Elapsed > Patience) throw new TimeoutException($"not {what}: {Describe(s)}");
        }
    }

    public Task<Status> Sees(int n) => Until($"connected to {n}", s => s.Devices.Count(d => d.IsConnected) == n);
    public Task<int> Copy(string text) => Node.CopyAsync(Clip.OfText(text));
    public Task<Event.Received> Gets(string text) => Wait<Event.Received>($"clip {text}", e => e.Apply && e.Clip.Text == text);

    /// <summary>The addresses in an invite are those of the network; tests stay on localhost.</summary>
    public async Task<string> Invite(bool compare = false)
    {
        var (invite, error) = await Node.OpenPairingAsync(compare);
        Assert.Null(error);
        return (invite! with { Hosts = ["127.0.0.1"] }).Url;
    }

    public static async Task Pair(TestDevice inviter, TestDevice joiner)
    {
        joiner.Node.Join(await inviter.Invite());
        var a = await inviter.Wait<Event.Compare>("digits");
        var b = await joiner.Wait<Event.Compare>("digits");
        Assert.Equal(a.Digits, b.Digits);
        inviter.Node.Answer(true);
        joiner.Node.Answer(true);
        await inviter.Wait<Event.Paired>("pairing");
        await joiner.Wait<Event.Paired>("pairing");
    }

    public static byte[] Bytes(int count, Func<int, int> f)
    {
        var b = new byte[count];
        for (var i = 0; i < count; i++) b[i] = (byte)f(i);
        return b;
    }
}
