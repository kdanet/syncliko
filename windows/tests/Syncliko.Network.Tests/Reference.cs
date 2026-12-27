using System.Diagnostics;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>Needs the Linux version: SYNCLIKO_REFERENCE is the path of its `syncliko`. Skipped without it.</summary>
public sealed class ReferenceFactAttribute : FactAttribute
{
    public ReferenceFactAttribute() { if (!Reference.IsThere) Skip = "SYNCLIKO_REFERENCE doesn't name the Linux version of syncliko"; }
}

/// <summary>The reference running as a service, talked to over its local socket like its own command line does.</summary>
sealed class Reference : IAsyncDisposable
{
    static readonly string? Program = Environment.GetEnvironmentVariable("SYNCLIKO_REFERENCE");
    public static bool IsThere => Program is not null && File.Exists(Program) && !OperatingSystem.IsWindows();
    static readonly TimeSpan Patience = TimeSpan.FromSeconds(30);

    readonly string _name;
    readonly bool _headless;
    readonly StringBuilder _said = new();
    Process _process = null!;
    Client _events = null!;

    public string Folder { get; } = TestDevice.NewFolder();
    public string Received => Path.Combine(Folder, "received");
    public int Port { get; } = FreePort();
    public Key Key { get; private set; }

    Reference(string name, bool headless) => (_name, _headless) = (name, headless);

    static int FreePort()
    {
        using var l = new TcpListener(IPAddress.Loopback, 0);
        l.Start();
        return ((IPEndPoint)l.LocalEndpoint).Port;
    }

    /// <summary>One connection to its socket: JSON, one object per line.</summary>
    public sealed class Client(Socket socket) : IDisposable
    {
        readonly StreamReader _read = new(new NetworkStream(socket, ownsSocket: true));

        public static async Task<Client> Connect(string path)
        {
            var s = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            try { await s.ConnectAsync(new UnixDomainSocketEndPoint(path)); return new Client(s); }
            catch { s.Dispose(); throw; }
        }

        public async Task Say(JsonObject o) => await socket.SendAsync(Encoding.UTF8.GetBytes(o.ToJsonString() + "\n"));

        /// <summary>The next answer, or the next one that is `what`.</summary>
        public async Task<JsonNode> Next(string? what = null, Func<JsonNode, bool>? right = null)
        {
            var seen = new List<string>();
            using var time = new CancellationTokenSource(Patience);
            try
            {
                while (await _read.ReadLineAsync(time.Token) is { } line)
                {
                    seen.Add(line.Length > 200 ? line[..200] : line);
                    var a = JsonNode.Parse(line)!;
                    var kind = (string)a["is"]!;
                    if ((what is null || kind == what) && (right is null || right(a))) return a;
                    if (kind == "error") break;
                }
            }
            catch (OperationCanceledException) { }
            throw new TimeoutException($"the reference didn't say {what}: {string.Join("; ", seen.TakeLast(8))}");
        }

        public async Task<JsonNode> Ask(JsonObject o, string? what = null) { await Say(o); return await Next(what); }
        public void Dispose() => _read.Dispose();
    }

    public static async Task<Reference> Start(string name, bool headless = false)
    {
        var r = new Reference(name, headless);
        await r.Run();
        return r;
    }

    async Task Run()
    {
        var home = Path.Combine(Folder, "home");
        var start = new ProcessStartInfo(Program!, ["run", "--no-discovery", "--port", Port.ToString(), "--name", _name]) { RedirectStandardError = true, RedirectStandardOutput = true, RedirectStandardInput = true };
        (start.Environment["SYNCLIKO_HOME"], start.Environment["SYNCLIKO_RECEIVED"], start.Environment["HOME"]) = (home, Received, Folder);
        // Without a display it takes itself for a server.
        start.Environment.Remove("DISPLAY");
        start.Environment.Remove("WAYLAND_DISPLAY");
        if (!_headless) start.Environment["WAYLAND_DISPLAY"] = "none";
        _process = Process.Start(start)!;
        _process.OutputDataReceived += (_, e) => { lock (_said) _said.AppendLine(e.Data); };
        _process.ErrorDataReceived += (_, e) => { lock (_said) _said.AppendLine(e.Data); };
        _process.BeginOutputReadLine();
        _process.BeginErrorReadLine();
        for (var attempt = 0; ; attempt++)
        {
            try { _events = await Client.Connect(Path.Combine(home, "syncliko.sock")); break; }
            catch (SocketException) when (attempt < 200 && !_process.HasExited) { await Task.Delay(50); }
            catch (SocketException e) { lock (_said) throw new InvalidOperationException($"the reference doesn't start: {_said}", e); }
        }
        await _events.Ask(new() { ["do"] = "watch" }, "ok");
        Key = Network.Key.Parse((string)(await Ask(new() { ["do"] = "status" }, "status"))["key"]!)!.Value;
    }

    public Task<Client> Connect() => Client.Connect(Path.Combine(Folder, "home", "syncliko.sock"));

    /// <summary>One question on a connection of its own.</summary>
    public async Task<JsonNode> Ask(JsonObject o, string? what = null)
    {
        using var c = await Connect();
        return await c.Ask(o, what);
    }

    public Task<JsonNode> Event(string what, Func<JsonNode, bool>? right = null) => _events.Next(what, right);

    public async Task Sees(int n)
    {
        for (var time = Stopwatch.StartNew(); ; await Task.Delay(30))
        {
            var s = await Ask(new() { ["do"] = "status" }, "status");
            if (s["devices"]!.AsArray().Count(d => (string)d!["state"]! is "connected" or "overlay") == n) return;
            if (time.Elapsed > Patience) throw new TimeoutException($"the reference isn't connected to {n}: {s.ToJsonString()}");
        }
    }

    public Task<JsonNode> Copy(byte[] data, string? mime = null, bool secret = false) =>
        Ask(new() { ["do"] = "copy", ["data"] = Convert.ToBase64String(data), ["mime"] = mime, ["secret"] = secret }, "sent");
    public Task<JsonNode> Copy(string text) => Copy(Encoding.UTF8.GetBytes(text));
    public async Task Gets(string text) => await Event("clip", e => (bool)e["apply"]! && Encoding.UTF8.GetString(Convert.FromBase64String((string)e["data"]!)) == text);

    /// <summary>`asks`: what to say to it first. Returns the connection on which the pairing goes on.</summary>
    async Task<Client> Begin(JsonObject asks) { var c = await Connect(); await c.Say(asks); return c; }

    public async Task Pair(TestDevice other, bool invites, bool? limited = null)
    {
        using var c = await Begin(invites ? new() { ["do"] = "pair" } : new() { ["do"] = "join", ["invite"] = await other.Invite() });
        if (invites) other.Node.Join((Invite.Parse((string)(await c.Next("invite"))["url"]!)! with { Hosts = ["127.0.0.1"] }).Url);
        var ours = await other.Wait<Network.Event.Compare>("digits");
        var theirs = await c.Next("compare");
        Assert.Equal(ours.Digits, (string)theirs["digits"]!);
        Assert.Equal((_name, ours.Devices, !ours.Adds), (ours.Name, (int)theirs["devices"]!, (bool)theirs["adds"]!));
        other.Node.Answer(true, limited);
        await c.Say(new() { ["do"] = "answer", ["yes"] = true });
        await c.Next("done");
        await other.Wait<Network.Event.Paired>("pairing");
    }

    /// <summary>Without a goodbye, as when the power fails.</summary>
    public async Task Kill()
    {
        _process.Kill();
        await _process.WaitForExitAsync();
        _events.Dispose();
    }

    public async Task Restart() => await Run();

    public async ValueTask DisposeAsync()
    {
        if (!_process.HasExited) await Kill();
        _process.Dispose();
        Directory.Delete(Folder, recursive: true);
    }
}
