using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Text;
using System.Text.Json.Nodes;
using Syncliko.Client;

// The language is one for all.
[assembly: CollectionBehavior(DisableTestParallelization = true)]

/// <summary>A thread like the window's: everything the models await comes back to it.</summary>
sealed class OneThread : SynchronizationContext
{
    readonly BlockingCollection<(SendOrPostCallback Do, object? With)> _work = [];

    public override void Post(SendOrPostCallback d, object? state) => _work.Add((d, state));

    public static void Run(Func<Task> test)
    {
        var before = Current;
        var me = new OneThread();
        SetSynchronizationContext(me);
        try
        {
            var task = test();
            task.ContinueWith(_ => me._work.Add((_ => { }, null)), TaskScheduler.Default);
            var end = Environment.TickCount64 + 20_000;
            while (!task.IsCompleted)
            {
                if (!me._work.TryTake(out var w, TimeSpan.FromSeconds(1))) { if (Environment.TickCount64 > end) throw new TimeoutException(); continue; }
                w.Do(w.With);
            }
            task.GetAwaiter().GetResult();
        }
        finally { SetSynchronizationContext(before); }
    }

    public static async Task Until(Func<bool> what)
    {
        for (var i = 0; !what(); i++) { if (i > 1000) Assert.Fail("It didn't happen in 10 s"); await Task.Delay(10); }
    }
}

/// <summary>An agent on a real named pipe that answers as the test tells it to.</summary>
sealed class FakeAgent : IAsyncDisposable
{
    readonly CancellationTokenSource _stop = new();
    readonly ConcurrentBag<NamedPipeServerStream> _open = [];
    readonly List<NamedPipeServerStream> _watchers = [];
    readonly Task _loop;

    public string Name { get; } = $"syncliko-test-{Guid.NewGuid():N}";
    /// <summary>Everything asked, except for status, files and watch.</summary>
    public ConcurrentQueue<string> Asked { get; } = [];
    public volatile string Status = """{"is":"status","key":"me","name":"PC","port":47833,"paused":false,"limited":false,"networks":[],"devices":[],"orphans":[]}""";
    public volatile string Files = """{"is":"files","files":[]}""";
    /// <summary>Lines in answer to a line. Null closes the connection.</summary>
    public Func<JsonNode, string[]?> Answer { get; set; } = _ => ["""{"is":"ok"}"""];
    /// <summary>Connections closed by the other side after pair or join.</summary>
    public int Left;

    public FakeAgent() => _loop = Loop();

    public AgentClient Client(int attempts = 5) => new(new AgentPipe(Name, () => false, attempts, 20).Connect);

    async Task Loop()
    {
        try
        {
            while (true)
            {
                var s = Pipe();
                _open.Add(s);
                await s.WaitForConnectionAsync(_stop.Token).ConfigureAwait(false);
                _ = Task.Run(() => Serve(s));
            }
        }
        catch (OperationCanceledException) { }
    }

    /// <summary>On Windows it belongs to the user, as the agent's does, and not to all administrators.</summary>
    NamedPipeServerStream Pipe()
    {
        const int most = NamedPipeServerStream.MaxAllowedServerInstances;
        if (!OperatingSystem.IsWindows()) return new(Name, PipeDirection.InOut, most, PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        using var me = System.Security.Principal.WindowsIdentity.GetCurrent();
        var s = new PipeSecurity();
        s.SetOwner(me.User!);
        s.AddAccessRule(new PipeAccessRule(me.User!, PipeAccessRights.FullControl, System.Security.AccessControl.AccessControlType.Allow));
        return NamedPipeServerStreamAcl.Create(Name, PipeDirection.InOut, most, PipeTransmissionMode.Byte, PipeOptions.Asynchronous, 65_536, 65_536, s);
    }

    async Task Serve(NamedPipeServerStream s)
    {
        var pairs = false;
        try
        {
            using var r = new StreamReader(s, leaveOpen: true);
            while (await r.ReadLineAsync(_stop.Token) is { } line)
            {
                var ask = JsonNode.Parse(line)!;
                var what = (string)ask["do"]!;
                pairs |= what is "pair" or "join";
                if (what == "status") { await Write(s, Status); continue; }
                if (what == "files") { await Write(s, Files); continue; }
                if (what == "watch") { lock (_watchers) _watchers.Add(s); await Write(s, """{"is":"ok"}"""); continue; }
                Asked.Enqueue(line);
                if (Answer(ask) is not { } lines) { s.Dispose(); return; }
                foreach (var a in lines) await Write(s, a);
            }
        }
        catch (Exception e) when (e is IOException or OperationCanceledException or ObjectDisposedException) { }
        finally { if (pairs) Interlocked.Increment(ref Left); await s.DisposeAsync(); }
    }

    static async Task Write(Stream s, string line) { await s.WriteAsync(Encoding.UTF8.GetBytes(line + "\n")); await s.FlushAsync(); }

    /// <summary>Tells everybody who watches.</summary>
    public async Task Event(string line) { NamedPipeServerStream[] all; lock (_watchers) all = [.. _watchers]; foreach (var w in all) if (w.IsConnected) await Write(w, line); }

    public async ValueTask DisposeAsync() { _stop.Cancel(); await _loop; foreach (var s in _open) await s.DisposeAsync(); }
}

sealed class FakeUi : IUi
{
    public bool Yes = true, MineYes = true, Verified = true;
    public Removal How = Removal.Sold;
    public Action<IReadOnlyList<MineRow>> Tick = _ => { };
    public IReadOnlyList<string> Files = [];
    public string? Copied, Shown;
    public Uri? Page;
    public List<string> Reasons = [];
    public List<(string Name, string Note, bool Mine)> Offered = [];

    public Task<bool> Confirm(string title, string body, string button) => Task.FromResult(Yes);
    public Task<Removal> AskRemoval(string device) => Task.FromResult(How);
    public Task<bool> AskMine(IReadOnlyList<MineRow> rows) { Offered = [.. rows.Select(r => (r.Name, r.Note, r.IsMine))]; Tick(rows); return Task.FromResult(MineYes); }
    public Task<IReadOnlyList<string>> PickFiles(string device) => Task.FromResult(Files);
    public string? Folder;
    public Task<string?> PickFolder(string device) => Task.FromResult(Folder);
    public Task<bool> Verify(string reason) { Reasons.Add(reason); return Task.FromResult(Verified); }
    public void ShowInFolder(string path) => Shown = path;
    public void OpenPage(Uri page) => Page = page;
    public void CopySecret(string text) => Copied = text;
}
