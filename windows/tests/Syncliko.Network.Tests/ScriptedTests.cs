using System.Net;
using System.Net.Sockets;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>One of our nodes against devices that do exactly what a test tells them, right or wrong.</summary>
public partial class ScriptedTests
{
    /// <summary>A member of the network, played by the test.</summary>
    sealed class Player(FileIdentity identity) : IDisposable
    {
        public FileIdentity Identity { get; } = identity;
        Secured _secured = null!;

        public async Task Call(Node node)
        {
            var tls = new Tls(Identity);
            _secured = await tls.ConnectAsync("127.0.0.1", node.Port, node.Key, CancellationToken.None);
        }

        public Task Say(Message m) => SayRaw(m.Encode().Encode());
        public async Task SayRaw(byte[] frames) => await _secured.Stream.WriteAsync(frames);

        /// <summary>The next message of that kind. Null: hung up.</summary>
        public async Task<T?> Hear<T>(Func<T, bool>? right = null) where T : Message
        {
            using var time = new CancellationTokenSource(TimeSpan.FromSeconds(20));
            try
            {
                while (true)
                {
                    var prefix = new byte[Frame.Prefix];
                    await _secured.Stream.ReadExactlyAsync(prefix, time.Token);
                    var (h, p) = Frame.Lengths(prefix)!.Value;
                    var (header, payload) = (new byte[h], new byte[p]);
                    await _secured.Stream.ReadExactlyAsync(header, time.Token);
                    await _secured.Stream.ReadExactlyAsync(payload, time.Token);
                    if (Message.Decode(new Frame(prefix[0], header, payload)) is T m && (right is null || right(m))) return m;
                }
            }
            catch (Exception e) when (e is EndOfStreamException or IOException) { return null; }
        }

        /// <summary>Up to the point where clips may flow. Returns the node's hello.</summary>
        public async Task<Hello?> Connect(Node node, DeviceNetwork net, string run = "one", ulong seq = 1, Func<Hello, Hello>? change = null)
        {
            await Call(node);
            await Say(Summary(net));
            Assert.Equal(net.Digest.ToString(), (await Hear<NetState>())!.Nets.Single().Digest);
            var hello = new Hello { DeviceName = "Player", Mode = "auto", Os = "test", Now = (ulong)Clock.Wall(), ProtocolVersion = 2, Run = run, Seq = seq };
            await Say(change is null ? hello : change(hello));
            return await Hear<Hello>();
        }

        public static NetState Summary(DeviceNetwork n) => new() { Nets = [new() { Count = (uint)n.Count, Digest = n.Digest.ToString(), Net = n.Id.ToString() }] };
        public void HangUp() => _secured.Dispose();
        public void Dispose() { _secured?.Dispose(); Identity.Dispose(); }
    }

    /// <summary>A node that is in a network with these already.</summary>
    static async Task<(TestDevice, DeviceNetwork)> With(params (Player Player, Role Role)[] others)
    {
        var folder = TestDevice.NewFolder();
        var state = Path.Combine(folder, "state");
        DeviceNetwork net;
        using (var me = FileIdentity.Open(state))
        {
            net = DeviceNetwork.Start(me, "Node", "test");
            foreach (var (p, role) in others) net.Add(me, p.Identity.Spki, role, "Player", "test");
            var store = new Store(state, me.Key);
            store.Networks.Add(net);
            store.Save();
        }
        return (await TestDevice.Start("Node", folder: folder), net);
    }

    static Player New() => new(FileIdentity.Temporary());

    static ClipHeader Header(Clip c, Player origin, DeviceNetwork net, ulong stamp) => c.Header with { Net = net.Id.ToString(), Origin = origin.Identity.Key.ToString(), Stamp = stamp };

    [Fact]
    public async Task A_big_clip_goes_on_from_another_device()
    {
        using var p = New(); using var q = New();
        var (node, net) = await With((p, Role.Full), (q, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net); await q.Connect(node.Node, net);
        var clip = Clip.OfImage("image/png", TestDevice.Bytes(700_000, i => i >> 3));
        var h = Header(clip, p, net, (ulong)Clock.Wall());
        await p.Say(new ClipMessage(h));
        Assert.Equal(0UL, (await p.Hear<Want>())!.Offset);
        await q.Say(new ClipMessage(h));
        await p.Say(new ClipChunk { Id = h.Id, Offset = 0, Payload = clip.Content.AsMemory(0, Protocol.Chunk) });
        await Task.Delay(200);
        p.HangUp();
        var want = (await q.Hear<Want>())!;
        Assert.Equal((h.Id, (ulong)Protocol.Chunk), (want.Id, want.Offset));
        for (var at = Protocol.Chunk; at < clip.Content.Length; at += Protocol.Chunk)
            await q.Say(new ClipChunk { Id = h.Id, Offset = (ulong)at, Payload = clip.Content.AsMemory(at, Math.Min(Protocol.Chunk, clip.Content.Length - at)) });
        Assert.True((await node.Wait<Event.Received>("the image")).Clip.Content.AsSpan().SequenceEqual(clip.Content));
        Assert.Equal(h.Id, (await q.Hear<Ack>())!.Id);
    }

    [Fact]
    public async Task Old_calls_and_copied_keys_are_noticed()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        Assert.NotNull(await p.Connect(node.Node, net, "one", 5));
        Assert.Null(await p.Connect(node.Node, net, "one", 5));
        Assert.NotNull(await p.Connect(node.Node, net, "one", 6));
        Assert.NotNull(await p.Connect(node.Node, net, "two", 1));
        Assert.Null(await p.Connect(node.Node, net, "one", 7));
        await node.Wait<Event.Cloned>("the warning");
    }

    [Fact]
    public async Task Nothing_but_statements_before_hello()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Call(node.Node);
        await p.Say(Player.Summary(net));
        await p.Hear<NetState>();
        await p.Say(new ClipMessage(Header(Clip.OfText("рано"), p, net, 1)) { Payload = "рано"u8.ToArray() });
        Assert.Null(await p.Hear<Hello>());
        Assert.Null(await node.Node.CurrentAsync());
    }

    [Fact]
    public async Task Whoever_was_removed_hears_why()
    {
        using var p = New();
        var (node, before) = await With((p, Role.Full));
        await using var _ = node;
        Assert.Null(await node.Node.RemoveAsync([p.Identity.Key]));
        await p.Call(node.Node);
        await p.Say(Player.Summary(before));
        await p.Hear<NetState>();
        await p.Say(new NetDone());
        var m = (await p.Hear<NetStatement>())!;
        var removal = Statement.Parse(m.Payload.ToArray(), Crypto.Unb64(m.Sig)!)!;
        Assert.Single(before.Take([removal]));
        Assert.Null(before.View.RoleOf(p.Identity.Key));
        await p.Hear<NetDone>();
        await p.Say(new NetDone());
        // The last words get through though we go on talking.
        for (var i = 0; i < 50; i++) await p.Say(new Ping());
        Assert.Equal("unauthorized", (await p.Hear<ErrorMessage>())!.Code);
        Assert.Null(await p.Hear<Hello>());
    }

    [Fact]
    public async Task A_limited_device_has_no_say_in_the_order()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Limited));
        await using var _ = node;
        await p.Connect(node.Node, net, change: h => h with { Highest = ClipRules.MaxStamp });
        await node.Copy("наше");
        var ours = (await node.Node.CurrentAsync())!;
        // It learns the id from our hello, and claims to have the same copy with the greatest stamp there is.
        await p.Say(new ClipMessage(ours.Header with { Net = net.Id.ToString(), Stamp = ClipRules.MaxStamp }) { Payload = ours.Content });
        await p.Hear<Ack>();
        await node.Copy("следующее");
        Assert.InRange((await node.Node.CurrentAsync())!.Header.Stamp, 1UL, (ulong)Clock.Wall() + 1_000);
    }

    [Fact]
    public async Task Impossible_stamps_end_the_connection()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        Assert.Null(await p.Connect(node.Node, net, change: h => h with { Highest = ulong.MaxValue }));
        Assert.NotNull(await p.Connect(node.Node, net, seq: 2));
        await p.Say(new ClipMessage(Header(Clip.OfText("a"), p, net, ulong.MaxValue)) { Payload = "a"u8.ToArray() });
        Assert.Null(await p.Hear<Ack>());
        await node.Sees(0);
    }

    [Fact]
    public async Task A_changed_content_and_an_old_copy_stay_off_the_clipboard()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        var clip = Clip.OfText("верно");
        await p.Say(new ClipMessage(Header(clip, p, net, 10)) { Payload = System.Text.Encoding.UTF8.GetBytes("ложно") });
        Assert.Equal("hashMismatch", (await p.Hear<ErrorMessage>())!.Code);
        await p.Say(new ClipMessage(Header(clip, p, net, 11) with { Age = 121_000 }) { Payload = clip.Content });
        Assert.False((await node.Wait<Event.Received>("the old copy")).Apply);
        Assert.Null(await node.Node.CurrentAsync());
    }

    [Fact]
    public async Task A_wrong_clock_is_reported()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net, change: h => h with { Now = h.Now + 600_000 });
        Assert.InRange((await node.Wait<Event.WrongClock>("the warning")).By, 590_000, 610_000);
    }
}
