using System.Net;
using System.Net.Sockets;
using System.Text;
using Xunit;

namespace Syncliko.Network.Tests;

// What a device may not get, claim or use up, whoever it is.
public partial class ScriptedTests
{
    /// <summary>The state of a node that is in these networks already.</summary>
    static async Task<TestDevice> In(params Func<IIdentity, DeviceNetwork>[] networks)
    {
        var folder = TestDevice.NewFolder();
        var state = Path.Combine(folder, "state");
        using (var me = FileIdentity.Open(state))
        {
            var store = new Store(state, me.Key);
            foreach (var n in networks) store.Networks.Add(n(me));
            store.Save();
        }
        return await TestDevice.Start("Node", folder: folder);
    }

    static ClipMessage TextFrom(Player p, DeviceNetwork net, string text, ulong? stamp = null)
    {
        var clip = Clip.OfText(text);
        return new ClipMessage(Header(clip, p, net, stamp ?? (ulong)Clock.Wall())) { Payload = clip.Content };
    }

    static Task Chunk(Player p, Clip clip, int at) =>
        p.Say(new ClipChunk { Id = clip.Header.Id, Offset = (ulong)at, Payload = clip.Content.AsMemory(at, Math.Min(Protocol.Chunk, clip.Content.Length - at)) });

    /// <summary>The next copy or offer, whatever it is.</summary>
    static async Task<Clip> NextClip(TestDevice node)
    {
        using var time = new CancellationTokenSource(TimeSpan.FromSeconds(20));
        while (true)
            switch (await node.Events.Reader.ReadAsync(time.Token))
            {
                case Event.Received r: return r.Clip;
                case Event.Offered o: return o.Clip;
            }
    }

    [Fact]
    public async Task A_copy_from_one_network_stays_there()
    {
        using var p = New(); using var q = New();
        DeviceNetwork one = null!, two = null!;
        await using var node = await In(
            me => { one = DeviceNetwork.Start(me, "Node", "test"); one.Add(me, p.Identity.Spki, Role.Full, "P", "test"); return one; },
            me => { two = DeviceNetwork.Start(me, "Node", "test"); two.Add(me, q.Identity.Spki, Role.Full, "Q", "test"); return two; });
        await p.Connect(node.Node, one); await q.Connect(node.Node, two);
        var m = TextFrom(p, one, "только для первой сети");
        await p.Say(m);
        await node.Gets("только для первой сети");
        // Our hello tells Q the id of our current copy, but no more.
        await q.Say(new Want { Id = m.Header.Id });
        Assert.Equal("gone", (await q.Hear<ErrorMessage>())!.Code);
        await p.Say(new Want { Id = m.Header.Id });
        Assert.Equal(m.Header.Id, (await p.Hear<ClipChunk>())!.Id);
    }

    [Fact]
    public async Task A_copy_for_one_device_is_not_given_to_another()
    {
        using var p = New(); using var q = New();
        var (node, net) = await With((p, Role.Full), (q, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net); await q.Connect(node.Node, net);
        await node.Sees(2);
        Assert.Equal(1, await node.Node.CopyAsync(Clip.OfText("только для Q"), [q.Identity.Key]));
        await q.Hear<ClipMessage>();
        await p.Say(new AskClip());
        Assert.Equal("rejected", (await p.Hear<ErrorMessage>())!.Code);
        // What was copied last stays what it was: here, nothing.
        await q.Say(new AskClip());
        Assert.Equal("nothing copied yet", (await q.Hear<ErrorMessage>())!.Message);
        await node.Copy("всем");
        node.Node.SetMode(Mode.Paused);
        await q.Hear<Hello>(h => h.Mode == "paused");
        await q.Say(new AskClip());
        Assert.Equal("paused", (await q.Hear<ErrorMessage>())!.Message);
    }

    [Fact]
    public async Task Whoever_acknowledges_is_known_by_its_key()
    {
        using var p = New(); using var q = New();
        var (node, net) = await With((p, Role.Full), (q, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net, change: h => h with { DeviceName = "P" });
        await q.Connect(node.Node, net, change: h => h with { DeviceName = "Q" });
        await p.Say(new Ack { Device = q.Identity.Key.ToString(), Id = "x" });
        Assert.Equal("P", (await node.Wait<Event.Delivered>("the news")).To);
    }

    [Fact]
    public async Task A_limited_device_tells_only_its_own_address()
    {
        using var p = New(); using var q = New(); using var r = New();
        var (node, net) = await With((p, Role.Limited), (q, Role.Full), (r, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        List<Endpoint> somewhere = [new() { Host = "192.0.2.1", Kind = "lan", Port = 1 }];
        await p.Say(new Peers { List = [new() { Key = q.Identity.Key.ToString(), Endpoints = somewhere, Seen = ulong.MaxValue }, new() { Key = p.Identity.Key.ToString(), Endpoints = somewhere }] });
        await p.Say(new AskClip());
        await node.Wait<Event.Asked>("the question, which came after the addresses");
        await r.Connect(node.Node, net);
        var told = (await r.Hear<Peers>())!.List.Select(x => x.Key).ToList();
        Assert.Contains(p.Identity.Key.ToString(), told);
        Assert.DoesNotContain(q.Identity.Key.ToString(), told);
    }

    [Fact]
    public async Task Addresses_are_passed_on_only_if_they_look_like_some()
    {
        using var p = New(); using var r = New();
        var (node, net) = await With((p, Role.Full), (r, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        // Written into a header for others these would grow beyond what a frame can carry.
        await p.Say(new Peers
        {
            List = [new() { Key = p.Identity.Key.ToString(), Endpoints = [new() { Host = new string('\u0001', 200), Kind = "lan", Port = 1 }, new() { Host = "192.0.2.1", Kind = new string('x', 8_000), Port = 1 }] }],
        });
        await p.Say(TextFrom(p, net, "после адресов"));
        await node.Gets("после адресов");
        await r.Connect(node.Node, net);
        var e = Assert.Single((await r.Hear<Peers>())!.List.Single(x => x.Key == p.Identity.Key.ToString()).Endpoints);
        Assert.Equal(("192.0.2.1", "lan"), (e.Host, e.Kind));
    }

    [Fact]
    public async Task An_impossible_stamp_of_the_current_copy_ends_the_connection()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        Current Of(ulong stamp) => new() { Age = 5_000, Id = "x", Origin = p.Identity.Key.ToString(), Stamp = stamp };
        Assert.Null(await p.Connect(node.Node, net, change: h => h with { Current = Of(ClipRules.MaxStamp + 1) }));
        // A possible one counts as seen.
        var stamp = (ulong)Clock.Wall() + 3_600_000;
        Assert.NotNull(await p.Connect(node.Node, net, seq: 2, change: h => h with { Current = Of(stamp) }));
        await node.Copy("новее");
        Assert.Equal(stamp + 1, (await node.Node.CurrentAsync())!.Header.Stamp);
    }

    [Fact]
    public async Task Pausing_stops_a_big_copy_halfway()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        var clip = Clip.OfImage("image/png", TestDevice.Bytes(500_000, i => i >> 3));
        await p.Say(new ClipMessage(Header(clip, p, net, (ulong)Clock.Wall())));
        await p.Hear<Want>();
        await Chunk(p, clip, 0);
        node.Node.SetMode(Mode.Paused);
        await p.Hear<Hello>(h => h.Mode == "paused");
        await Chunk(p, clip, Protocol.Chunk);
        await p.Say(new AskClip());
        await p.Hear<ErrorMessage>(); // by now it has seen the rest
        node.Node.SetMode(Mode.Auto);
        await p.Hear<Hello>(h => h.Mode == "auto");
        await p.Say(TextFrom(p, net, "после паузы"));
        Assert.Equal("после паузы", (await NextClip(node)).Text);
    }

    [Fact]
    public async Task Removed_while_a_big_copy_is_on_its_way()
    {
        using var p = New(); using var q = New();
        DeviceNetwork one = null!, two = null!;
        await using var node = await In(
            me => { one = DeviceNetwork.Start(me, "Node", "test"); one.Add(me, p.Identity.Spki, Role.Full, "P", "test"); one.Add(me, q.Identity.Spki, Role.Full, "Q", "test"); return one; },
            me => { two = DeviceNetwork.Start(me, "Node", "test"); two.Add(me, p.Identity.Spki, Role.Full, "P", "test"); return two; });
        await p.Call(node.Node);
        await p.Say(new NetState { Nets = [.. Player.Summary(one).Nets, .. Player.Summary(two).Nets] });
        await p.Hear<NetState>();
        await p.Say(new Hello { DeviceName = "P", Mode = "auto", Os = "test", Now = (ulong)Clock.Wall(), ProtocolVersion = 2, Run = "one", Seq = 1 });
        await p.Hear<Hello>();
        await q.Connect(node.Node, one);
        var clip = Clip.OfImage("image/png", TestDevice.Bytes(300_000, i => i >> 3));
        await p.Say(new ClipMessage(Header(clip, p, one, (ulong)Clock.Wall())));
        await p.Hear<Want>();
        var removal = one[one.Remove(q.Identity, new SortedSet<Key> { p.Identity.Key })]!;
        await q.Say(new NetStatement { Sig = Crypto.B64(removal.Signature), Payload = removal.Bytes });
        // They still share the other network.
        await node.Until("removed", s => s.Devices.Single(d => d.Key == p.Identity.Key).Nets.Count == 1);
        await Chunk(p, clip, 0); await Chunk(p, clip, Protocol.Chunk);
        await p.Say(TextFrom(p, two, "в другой сети"));
        Assert.Equal("в другой сети", (await NextClip(node)).Text);
    }

    [Fact]
    public async Task Offers_do_not_push_out_our_own_copies()
    {
        using var p = New(); using var q = New();
        var (node, net) = await With((p, Role.Limited), (q, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net); await q.Connect(node.Node, net);
        await node.Sees(2);
        await node.Copy("наше");
        for (var i = 0; i < 4; i++) await p.Say(TextFrom(p, net, $"предложение {i}"));
        await node.Wait<Event.Offered>("the last one", e => e.Clip.Text == "предложение 3");
        await q.Say(new Want { Id = (await node.Node.CurrentAsync())!.Header.Id });
        Assert.Equal("наше", Encoding.UTF8.GetString((await q.Hear<ClipChunk>())!.Payload.Span));
    }

    /// <summary>Up to the digits, as the joining side.</summary>
    static async Task<(Pairing, Hash Net)> Pair(Player p, TestDevice node, string url)
    {
        await p.Call(node.Node);
        var pairing = new Pairing(How.Invite, p.Identity.Key, node.Node.Key, Invite.Parse(url)!.Token, new Card("P", "test", false, null, 1));
        await p.Say(pairing.First);
        var answer = (await p.Hear<PairNonce>())!;
        await p.Say(pairing.Nonce(answer, answer.Encode().Header));
        pairing.Pending((await p.Hear<PairPending>())!);
        Assert.Equal(pairing.Digits, (await node.Wait<Event.Compare>("digits")).Digits);
        node.Node.Answer(true);
        return (pairing, Hash.Parse((await p.Hear<PairConfirm>())!.Net)!.Value);
    }

    [Fact]
    public async Task Taking_time_over_the_digits_and_saying_yes_twice_is_fine()
    {
        using var p = New();
        await using var node = await TestDevice.Start("Node");
        var (pairing, id) = await Pair(p, node, await node.Invite());
        // Comparing takes longer than any other step may.
        await Task.Delay(16_000);
        await p.Say(pairing.Confirm);
        await p.Say(pairing.Confirm);
        await node.Wait<Event.Paired>("pairing");
        await Task.Delay(1_500);
        await p.Say(new NetState { Nets = [new() { Net = id.ToString(), Digest = DeviceNetwork.Unknown(id).Digest.ToString() }] });
        Assert.Equal(2U, (await p.Hear<NetState>())!.Nets.Single().Count);
    }

    [Fact]
    public async Task One_key_has_only_so_many_connections()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        var calls = new List<Player>();
        for (var i = 0; i < 9; i++)
        {
            var c = new Player(p.Identity);
            await c.Call(node.Node);
            calls.Add(c);
        }
        var last = calls[^1];
        try { await last.Say(Player.Summary(net)); } catch (IOException) { }
        Assert.Null(await last.Hear<NetState>());
        await calls[0].Say(Player.Summary(net));
        Assert.NotNull(await calls[0].Hear<NetState>());
        foreach (var c in calls) c.HangUp();
    }

    [Fact]
    public async Task Nobody_fills_the_memory_with_statements()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Call(node.Node);
        await p.Say(Player.Summary(DeviceNetwork.Unknown(net.Id)));
        await p.Hear<NetState>();
        var self = p.Identity.Key;
        var big = Encoding.UTF8.GetBytes($"[\"later\",\"{net.Id}\",\"{self}\",\"{net.Id}\",\"{new string('x', 60_000)}\"]");
        try { for (var i = 0; i < 150; i++) await p.Say(new NetStatement { Sig = "", Payload = big }); await p.Say(new NetDone()); }
        catch (IOException) { return; }
        await p.Hear<NetDone>(); // what goes with the first round
        Assert.Null(await p.Hear<NetDone>());
    }

    [Fact]
    public async Task A_big_copy_is_sent_only_so_often_at_a_time()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        await node.Sees(1);
        await node.Node.CopyAsync(Clip.OfImage("image/png", TestDevice.Bytes(8_000_000, i => i >> 3)));
        var id = (await p.Hear<ClipMessage>())!.Header.Id;
        for (var i = 0; i < 12; i++) await p.Say(new Want { Id = id });
        var begun = 0;
        await p.Hear<ClipChunk>(c => { if (c.Offset == 0) begun++; return c.Offset + (ulong)c.Payload.Length == 8_000_000; });
        Assert.InRange(begun, 1, 4);
    }

    [Fact]
    public async Task Whoever_only_asks_and_never_listens_is_cut_off()
    {
        using var p = New();
        await using var node = await TestDevice.Start("Node");
        await p.Call(node.Node);
        var ping = new Ping().Encode().Encode();
        var many = Enumerable.Repeat(ping, 500).SelectMany(x => x).ToArray();
        // More than fits into the buffers of both ends; a stranger's 15 seconds aren't over by then.
        var stop = Task.Delay(TimeSpan.FromSeconds(10));
        var flood = Task.Run(async () => { try { while (true) await p.SayRaw(many); } catch (Exception e) when (e is IOException or SocketException) { } });
        Assert.Same(flood, await Task.WhenAny(flood, stop));
    }

    [Fact]
    public async Task Unanswered_questions_about_files_are_limited()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Limited));
        await using var _ = node;
        await p.Connect(node.Node, net);
        for (var i = 0; i < 200; i++) await p.Say(new FileOffer { Id = $"f{i}", Name = "x" });
        Assert.NotEqual("f0", (await p.Hear<FileCancel>())!.Id);
    }

    [Fact]
    public async Task Stopping_leaves_no_half_files_behind()
    {
        using var p = New();
        var (node, net) = await With((p, Role.Full));
        await using var _ = node;
        await p.Connect(node.Node, net);
        await p.Say(new FileOffer { Id = "f", Name = "x.bin", Size = 1_000 });
        await p.Hear<FileAccept>();
        await p.Say(new FileChunk { Id = "f", Offset = 0, Payload = new byte[500] });
        await p.Hear<FileProgress>();
        await node.Node.DisposeAsync();
        Assert.Empty(Directory.GetFiles(Path.Combine(node.Folder, "received"), "*", new EnumerationOptions { AttributesToSkip = 0 }));
    }
}
