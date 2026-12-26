using System.Diagnostics;
using System.IO.Pipes;
using System.Text;
using Syncliko.Network;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>A computer with a folder, a pipe and a key of its own. Elsewhere than on Windows the pipe is the socket the Linux version would use.</summary>
sealed class Computer : IAsyncDisposable
{
    static readonly TimeSpan Patience = TimeSpan.FromSeconds(30);

    public string Folder { get; } = Directory.CreateTempSubdirectory("syncliko-agent-").FullName;
    public string Received => Path.Combine(Folder, "received");
    public string Socket => Path.Combine(Folder, "syncliko.sock");
    /// <summary>What received files held when they were complete, and what the folder showed at that moment.</summary>
    public List<(string Content, string Visible)> Arrived { get; } = [];
    public Machine Machine { get; }
    public Service? Service { get; private set; }
    public Node Node => Service!.Node;
    public Options Options { get; init; } = new(Discover: false);

    public Computer()
    {
        var pipe = OperatingSystem.IsWindows() ? "syncliko-test-" + Guid.NewGuid() : Socket;
        Machine = new Machine
        {
            Folder = Folder, Received = Received,
            Identity = () => FileIdentity.Open(Folder),
            Pipe = first => new NamedPipeServerStream(pipe, PipeDirection.InOut, NamedPipeServerStream.MaxAllowedServerInstances, PipeTransmissionMode.Byte, PipeOptions.Asynchronous | (first ? PipeOptions.FirstPipeInstance : 0)),
            Connect = async () =>
            {
                var c = new NamedPipeClientStream(".", pipe, PipeDirection.InOut, PipeOptions.Asynchronous);
                try { await c.ConnectAsync(300); return c; }
                catch (Exception e) when (e is TimeoutException or IOException) { await c.DisposeAsync(); return null; }
            },
            Arrived = p =>
            {
                var visible = Directory.GetFiles(Received).Select(f => Path.GetFileName(f)!).Where(f => !f.StartsWith('.'));
                lock (Arrived) Arrived.Add((File.ReadAllText(p), string.Join(' ', visible)));
            },
        };
    }

    public static async Task<Computer> Start(string name, bool headless = false)
    {
        var c = new Computer { Options = new(headless, 0, name, false) };
        await c.Run();
        return c;
    }

    public async Task Run() => Service = await Service.Start(Machine, Options);
    public async Task Stop() { if (Service is { } s) await s.DisposeAsync(); Service = null; }

    public async ValueTask DisposeAsync() { await Stop(); Directory.Delete(Folder, recursive: true); }

    // ---- its command line

    /// <summary>A command that still runs: what it says can be read, and it can be answered.</summary>
    public sealed class Session(Task<int> code, StringWriter said, MemoryStream printed, System.IO.Pipelines.Pipe input)
    {
        public Task<int> Code => code;
        public string Said { get { lock (said) return said.ToString(); } }
        public byte[] Printed { get { lock (printed) return printed.ToArray(); } }
        public string Text => Encoding.UTF8.GetString(Printed);

        public async Task<string> Until(string text)
        {
            for (var t = Stopwatch.StartNew(); !(Said + Text).Contains(text); await Task.Delay(20))
                if (t.Elapsed > Patience || code.IsCompleted && !(Said + Text).Contains(text)) Assert.Fail($"no “{text}” in: {Said}{Text}");
            return Said + Text;
        }

        public async Task Type(string line) => await input.Writer.WriteAsync(Encoding.UTF8.GetBytes(line + "\n"));
        public void EndInput() => input.Writer.Complete();
    }

    sealed class LockedStream(MemoryStream to) : Stream
    {
        public override void Write(byte[] buffer, int offset, int count) { lock (to) to.Write(buffer, offset, count); }
        public override void Flush() { }
        public override bool CanRead => false; public override bool CanSeek => false; public override bool CanWrite => true;
        public override long Length => 0; public override long Position { get => 0; set { } }
        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
    }

    public Session Open(string line, byte[]? input = null, bool terminal = false)
    {
        var (command, json) = Arguments.Parse(line.Split(' '));
        var said = new StringWriter();
        var printed = new MemoryStream();
        var pipe = new System.IO.Pipelines.Pipe(new(pauseWriterThreshold: 0));
        if (input is not null) { pipe.Writer.WriteAsync(input).AsTask().Wait(); pipe.Writer.Complete(); }
        var t = new Terminal { In = pipe.Reader.AsStream(), Out = new LockedStream(printed), Say = TextWriter.Synchronized(new Locked(said)), OutIsTerminal = terminal, SayIsTerminal = terminal };
        return new Session(Task.Run(() => new Commands(Machine, t, json, Options).Run(command)), said, printed, pipe);
    }

    sealed class Locked(StringWriter to) : TextWriter
    {
        public override Encoding Encoding => Encoding.UTF8;
        public override void Write(char value) { lock (to) to.Write(value); }
        public override void Write(string? value) { lock (to) to.Write(value); }
    }

    public async Task<(int Code, string Said, string Text)> Do(string line, byte[]? input = null, bool terminal = false)
    {
        var s = Open(line, input ?? [], terminal);
        var code = await s.Code.WaitAsync(Patience * 2);
        return (code, s.Said, s.Text);
    }

    public async Task<string> Good(string line, byte[]? input = null)
    {
        var (code, said, text) = await Do(line, input);
        Assert.True(code == 0, $"`{line}` ended with {code}: {said}");
        return text;
    }

    public async Task<Status> Until(string what, Func<Status, bool> right)
    {
        for (var t = Stopwatch.StartNew(); ; await Task.Delay(30))
        {
            var s = await Node.StatusAsync();
            if (right(s)) return s;
            if (t.Elapsed > Patience) throw new TimeoutException($"not {what}: {string.Join(", ", s.Devices)}");
        }
    }

    public Task<Status> Sees(int n) => Until($"connected to {n}", s => s.Devices.Count(d => d.IsConnected) == n);

    /// <summary>The addresses in an invite are those of the network; tests stay on localhost.</summary>
    public static string Local(string text) => (Invite.Parse(text.Split('\n').First(l => l.StartsWith("syncliko://")).Trim())! with { Hosts = ["127.0.0.1"] }).Url;

    /// <summary>With the commands `pair` and `join`, as two people would.</summary>
    public async Task Pair(Computer other, string how = "pair")
    {
        var (a, b) = (Open(how), other.Open("join"));
        await b.Type(Local(await a.Until("syncliko://")));
        var digits = System.Text.RegularExpressions.Regex.Match(await a.Until("Pair?"), @"code\?\s+([\d ]+)").Groups[1].Value;
        Assert.Contains(digits, await b.Until("Pair?"));
        await a.Type("y");
        await b.Type("да");
        Assert.Equal((0, 0), (await a.Code.WaitAsync(Patience), await b.Code.WaitAsync(Patience)));
        Assert.Contains("Paired with", a.Said);
        await Sees(1);
    }
}
