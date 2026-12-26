using System.Net;
using System.Net.Sockets;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>One connection by itself, and the files on it.</summary>
public class WireTests
{
    /// <summary>Both ends of a connection on localhost.</summary>
    static async Task<(Secured Ours, Secured Theirs)> Connection()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        // Not disposed: the connections go on using their keys.
        var (a, b) = (FileIdentity.Temporary(), FileIdentity.Temporary());
        var accepting = Task.Run(async () => await new Tls(a).AcceptAsync(await listener.AcceptSocketAsync(), CancellationToken.None));
        var theirs = await new Tls(b).ConnectAsync("127.0.0.1", ((IPEndPoint)listener.LocalEndpoint).Port, a.Key, CancellationToken.None);
        return (await accepting, theirs);
    }

    static async Task<Message> Hear(Secured s)
    {
        using var time = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        var prefix = new byte[Frame.Prefix];
        await s.Stream.ReadExactlyAsync(prefix, time.Token);
        var (h, p) = Frame.Lengths(prefix)!.Value;
        var (header, payload) = (new byte[h], new byte[p]);
        await s.Stream.ReadExactlyAsync(header, time.Token);
        await s.Stream.ReadExactlyAsync(payload, time.Token);
        return Message.Decode(new Frame(prefix[0], header, payload));
    }

    [Fact]
    public async Task Reads_no_faster_than_the_node_can_follow()
    {
        var (ours, theirs) = await Connection();
        var got = 0;
        var wire = new Wire(ours, (_, _) => { Interlocked.Increment(ref got); return true; }, () => { });
        wire.Start();
        for (var i = 0; i < 100; i++) await theirs.Stream.WriteAsync(new Ack { Id = "x" }.Encode().Encode());
        for (var i = 0; i < 200 && Volatile.Read(ref got) < Wire.MostUnhandled; i++) await Task.Delay(50); // on a busy machine it takes a while
        await Task.Delay(300);
        Assert.Equal(Wire.MostUnhandled, Volatile.Read(ref got));
        for (var i = 0; i < 100; i++) wire.Handled();
        for (var i = 0; i < 100 && Volatile.Read(ref got) < 100; i++) await Task.Delay(50);
        Assert.Equal(100, Volatile.Read(ref got));
        wire.Close();
        theirs.Dispose();
    }

    [Fact]
    public async Task What_nobody_reads_does_not_pile_up()
    {
        var (ours, theirs) = await Connection();
        var over = new TaskCompletionSource();
        var wire = new Wire(ours, (_, _) => true, () => over.TrySetResult());
        wire.Start();
        // As when a member asks for a lot and never listens: the node itself answers each time.
        var answer = Message.Error("gone", new string('x', 30_000));
        for (var i = 0; i < 20_000; i++) wire.Send(answer);
        await over.Task.WaitAsync(TimeSpan.FromSeconds(10));
        theirs.Dispose();
    }

    [Fact]
    public async Task A_file_offered_again_at_the_last_moment_is_confirmed()
    {
        var (ours, theirs) = await Connection();
        var wire = new Wire(ours, (_, _) => true, () => { });
        wire.Start();
        var files = new Files(theirs.Peer, TestDevice.NewFolder(), _ => { });
        // Its task said "done" on a connection that is gone; the offer on the new one came too late for it.
        files.Ended(new Transfer("f", theirs.Peer, "x", 1, 1, false, FileState.Done, "x"), wire);
        Assert.Equal("f", Assert.IsType<FileDone>(await Hear(theirs)).Id);
        files.Ended(new Transfer("g", theirs.Peer, "x", 1, 1, false, FileState.Failed, Error: "x"), wire);
        Assert.Equal("g", Assert.IsType<FileCancel>(await Hear(theirs)).Id);
        wire.Close();
        theirs.Dispose();
    }

    [Fact]
    public async Task A_sender_that_ignores_the_window_is_stopped()
    {
        if (OperatingSystem.IsWindows()) return; // needs a disk that hangs: here a pipe nobody reads
        var (ours, theirs) = await Connection();
        var wire = new Wire(ours, (_, _) => true, () => { });
        wire.Start();
        var folder = TestDevice.NewFolder();
        var pipe = Path.Combine(folder, ".syncliko-" + Crypto.Sha256(System.Text.Encoding.UTF8.GetBytes(theirs.Peer + "f")).ToString()[..16].ToLowerInvariant());
        using (var make = System.Diagnostics.Process.Start("mkfifo", [pipe])) await make.WaitForExitAsync();
        var ended = new TaskCompletionSource<Transfer>();
        var files = new Files(theirs.Peer, folder, t => { if (t.State == FileState.Failed) ended.TrySetResult(t); });
        files.Received(new FileOffer { Id = "f", Name = "x" }, wire, trusted: true);
        var piece = new byte[1_000_000];
        for (var i = 0; i < 100; i++) files.Received(new FileChunk { Id = "f", Offset = (ulong)(i * piece.Length), Payload = piece }, wire, trusted: true);
        // The disk is back.
        using var read = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("cat", [pipe]) { RedirectStandardOutput = true })!;
        _ = read.StandardOutput.BaseStream.CopyToAsync(Stream.Null);
        Assert.Contains("too much", (await ended.Task.WaitAsync(TimeSpan.FromSeconds(10))).Error);
        wire.Close();
        theirs.Dispose();
    }
}
