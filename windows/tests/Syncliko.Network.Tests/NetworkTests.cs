using System.Collections.Concurrent;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using Xunit;
using static Syncliko.Network.Tests.TestDevice;

namespace Syncliko.Network.Tests;

/// <summary>Several devices on one machine, over real TCP and TLS. The scenarios of linux/crates/net/tests/network.rs, then some of our own.</summary>
public class NetworkTests
{
    [Fact]
    public async Task Paired_once_known_to_all()
    {
        await using var mac = await Start("Mac");
        await using var phone = await Start("Pixel");
        await using var pc = await Start("PC");
        await Pair(mac, phone);
        await mac.Sees(1); await phone.Sees(1);
        await Pair(pc, phone); // the PC shows the code, the phone brings it into its network
        foreach (var t in new[] { mac, phone, pc }) await t.Sees(2);
        Assert.Equal("Pixel", (await mac.Node.StatusAsync()).Devices.Single(d => d.Name == "PC").AddedBy);
        await mac.Wait<Event.Joined>("the news", e => e is { Name: "PC", By: "Pixel" });

        Assert.Equal(2, await pc.Copy("от ПК всем"));
        await mac.Gets("от ПК всем"); await phone.Gets("от ПК всем");
        await phone.Copy("https://a.example");
        await mac.Gets("https://a.example");
        Assert.Equal("url", (await pc.Gets("https://a.example")).Clip.Header.Kind);

        // A big one: announced, and fetched once by each.
        var image = Bytes(5_000_000, i => i * 7 >> 3);
        await mac.Node.CopyAsync(Clip.OfImage("image/png", image, secret: true));
        foreach (var t in new[] { phone, pc })
        {
            var c = await t.Wait<Event.Received>("image", e => e.Apply && e.Clip.IsImage);
            Assert.True(c.Clip.Content.AsSpan().SequenceEqual(image) && c.Clip.Header.Sensitive && c.From == "Mac");
        }

        // The phone is lost and removed on the PC. The Mac hears of it and stays.
        Assert.Null(await pc.Node.RemoveAsync([phone.Node.Key]));
        await phone.Wait<Event.Removed>("the news", e => e.By == "PC");
        await mac.Sees(1); await pc.Sees(1);
        await mac.Copy("после удаления");
        await pc.Gets("после удаления");
        Assert.True((await phone.Node.CurrentAsync())!.IsImage); // the phone still has the image and nothing newer
        Assert.Equal(0, await phone.Copy("я ещё тут"));
    }

    [Fact]
    public async Task Survives_a_restart_and_brings_what_was_missed()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        var (key, port) = (b.Node.Key, b.Node.Port);
        await b.Stop();
        await a.Sees(0);
        await a.Copy("пока тебя не было");
        await b.Restart("B");
        Assert.Equal((key, port), (b.Node.Key, b.Node.Port));
        await b.Gets("пока тебя не было");
        await b.Copy("и обратно");
        await a.Gets("и обратно");
    }

    [Fact]
    public async Task A_server_gets_nothing_by_itself()
    {
        await using var mac = await Start("Mac");
        await using var vps = await Start("vps-1", headless: true);
        await Pair(mac, vps);
        await mac.Sees(1); await vps.Sees(1);
        Assert.True((await vps.Node.StatusAsync()).IsLimited);
        Assert.Equal(0, await mac.Copy("секрет"));
        Assert.True(await vps.Node.AskAsync());
        var question = await mac.Wait<Event.Asked>("the question", e => e.Name == "vps-1");
        Assert.Null(await vps.Node.CurrentAsync());
        mac.Node.Give(question.Key, true);
        await vps.Gets("секрет");
        await vps.Copy("вывод команды");
        await mac.Wait<Event.Offered>("an offer", e => e.Clip.Text == "вывод команды" && e.From == "vps-1");
        Assert.Equal("секрет", (await mac.Node.CurrentAsync())!.Text);
        Assert.NotNull(await vps.Node.RemoveAsync([mac.Node.Key]));
    }

    [Fact]
    public async Task Files_arrive_whole_and_go_on_after_a_break()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        var path = Path.Combine(a.Folder, "отчёт.bin");
        var content = Bytes(30_000_000, i => i ^ i >> 9);
        await File.WriteAllBytesAsync(path, content);
        await a.Node.SendFileAsync(b.Node.Key, path);
        await b.Wait<Event.File>("a part", e => e.Transfer.Bytes > 3_000_000);
        a.Node.Switch(b.Node.Key, false); // hangs up in the middle
        await a.Sees(0);
        a.Node.Switch(b.Node.Key, true);
        var got = await b.Wait<Event.File>("the file", e => e.Transfer.State == FileState.Done);
        Assert.Equal("отчёт.bin", Path.GetFileName(got.Transfer.Path));
        Assert.True((await File.ReadAllBytesAsync(got.Transfer.Path!)).AsSpan().SequenceEqual(content));
        await a.Wait<Event.File>("the confirmation", e => e.Transfer.State == FileState.Done);
        await a.Node.SendFileAsync(b.Node.Key, path);
        Assert.Equal("отчёт 2.bin", Path.GetFileName((await b.Wait<Event.File>("a second one", e => e.Transfer.State == FileState.Done)).Transfer.Path));
        Assert.Empty(Directory.GetFiles(Path.Combine(b.Folder, "received"), ".syncliko-*"));
    }

    [Fact]
    public async Task Refuses_strangers_and_used_codes()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await using var c = await Start("C");
        var url = await a.Invite();
        b.Node.Join(url);
        await a.Wait<Event.Compare>("digits");
        a.Node.Answer(false);
        Assert.Equal(PairError.Declined, (await b.Wait<Event.PairingFailed>("a refusal")).Error);
        c.Node.Join(url);
        Assert.Equal(PairError.Expired, (await c.Wait<Event.PairingFailed>("a refusal")).Error);
        c.Node.Join("syncliko://pair/AAAA");
        Assert.Equal(PairError.BadInvite, (await c.Wait<Event.PairingFailed>("a refusal")).Error);
        Assert.Empty((await a.Node.StatusAsync()).Devices);
    }

    [Fact]
    public async Task Whoever_leaves_tells_the_others()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        Assert.Null(await b.Node.LeaveAsync());
        await a.Until("alone", s => s.Devices.Count == 0);
        Assert.Empty((await b.Node.StatusAsync()).Nets);
        // And can come back.
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
    }

    [Fact]
    public async Task Two_that_call_each_other_end_up_with_one_connection()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        for (var i = 0; i < 5; i++)
        {
            a.Node.Switch(b.Node.Key, false);
            await a.Sees(0);
            a.Node.Switch(b.Node.Key, true);
            a.Node.Wake(); b.Node.Wake();
            await a.Sees(1); await b.Sees(1);
            await Task.Delay(400);
            await a.Copy("раз");
            await b.Gets("раз");
        }
    }

    [Fact]
    public async Task Two_that_slept_find_each_other()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        // Both said goodbye, so by the rule neither may call the other.
        await Task.WhenAll(a.Node.SleepAsync(), b.Node.SleepAsync());
        await a.Sees(0); await b.Sees(0);
        await Task.Delay(3_000);
        await a.Sees(0);
        a.Node.Wake(); b.Node.Wake();
        await a.Sees(1); await b.Sees(1);
        // Waking up with a live connection keeps it.
        a.Node.Wake();
        await Task.Delay(4_000);
        await a.Sees(1);
    }

    [Fact]
    public async Task A_declined_pairing_leaves_nothing_behind()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await using var c = await Start("C");
        b.Node.Join(await a.Invite());
        await a.Wait<Event.Compare>("digits"); await b.Wait<Event.Compare>("digits");
        a.Node.Answer(true); // starts a network for this
        await Task.Delay(200);
        b.Node.Answer(false);
        foreach (var t in new[] { a, b }) await t.Wait<Event.PairingFailed>("a refusal", e => e.Error == PairError.Declined);
        Assert.Empty((await a.Node.StatusAsync()).Nets);
        Assert.Empty((await b.Node.StatusAsync()).Nets);
        // Two devices in different networks can't pair, so this fails if A kept one.
        await Pair(c, b);
        await b.Sees(1); // has C's network by now, so it can add A to it
        await Pair(b, a);
        foreach (var t in new[] { a, b, c }) await t.Sees(2);
    }

    // ---- not in the reference

    /// <summary>A local network in memory.</summary>
    sealed class Air
    {
        readonly ConcurrentDictionary<string, Found> _there = [];
        readonly List<Action<Found>> _listeners = [];
        readonly Lock _lock = new();

        public IDiscovery Join() => new Radio(this);

        sealed class Radio(Air air) : IDiscovery
        {
            string? _name;
            public void Browse(Action<Found> found, Action<string> lost)
            {
                lock (air._lock) { air._listeners.Add(found); foreach (var f in air._there.Values) found(f); }
            }
            public void Announce(Announcement a)
            {
                var f = new Found(_name = a.Instance, [IPAddress.Loopback], a.Port, a.Text.ToDictionary());
                lock (air._lock) { air._there[a.Instance] = f; foreach (var l in air._listeners) l(f); }
            }
            public void Dispose() { if (_name is not null) air._there.TryRemove(_name, out _); }
        }
    }

    [Fact]
    public async Task Found_nearby_and_recognised_by_a_tag()
    {
        var air = new Air();
        await using var a = await Start("A", discovery: air.Join());
        await using var b = await Start("B", discovery: air.Join());
        await using var c = await Start("C", discovery: air.Join());
        Assert.Empty(await b.Node.NearbyAsync());
        await a.Node.OpenPairingAsync(compare: true);
        for (var i = 0; (await b.Node.NearbyAsync()).Count == 0 && i < 100; i++) await Task.Delay(20);
        var there = Assert.Single(await b.Node.NearbyAsync());
        Assert.Equal(new NearbyDevice(a.Node.Key, "A"), there);
        b.Node.Join(there.Key);
        Assert.Equal((await a.Wait<Event.Compare>("digits")).Digits, (await b.Wait<Event.Compare>("digits")).Digits);
        a.Node.Answer(true); b.Node.Answer(true);
        await a.Sees(1); await b.Sees(1);
        Assert.Empty(await c.Node.NearbyAsync()); // the window is closed
        await Pair(b, c);
        // A and C know nothing of each other's addresses but what they hear.
        foreach (var t in new[] { a, b, c }) await t.Sees(2);
    }

    [Fact]
    public async Task A_paused_device_gets_nothing_until_it_resumes()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        b.Node.SetMode(Mode.Paused);
        await a.Until("told", s => s.Devices.Single().Link == Link.Paused);
        Assert.Equal(0, await a.Copy("потом"));
        b.Node.SetMode(Mode.Auto);
        await b.Gets("потом");
        b.Node.SetMode(Mode.Ask);
        await Task.Delay(300);
        Assert.Equal(0, await a.Copy("по просьбе"));
        Assert.True(await b.Node.AskAsync());
        await b.Gets("по просьбе");
    }

    [Fact]
    public async Task A_refused_file_stays_away()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        var path = Path.Combine(a.Folder, "big.bin");
        await File.WriteAllBytesAsync(path, new byte[60_000_000]);
        await a.Node.SendFileAsync(b.Node.Key, path);
        var id = (await b.Wait<Event.File>("a part", e => e.Transfer.Bytes > 1_000_000)).Transfer.Id;
        a.Node.Switch(b.Node.Key, false);
        await b.Sees(0);
        b.Node.CancelFile(id); // while the sender can't hear it
        a.Node.Switch(b.Node.Key, true);
        await using var events = a.Events.All().GetAsyncEnumerator();
        while (await events.MoveNextAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(20)))
        {
            if (events.Current is not Event.File { Transfer.State: var state and (FileState.Done or FileState.Failed) }) continue;
            Assert.Equal(FileState.Failed, state);
            break;
        }
        Assert.Empty(Directory.GetFiles(Path.Combine(b.Folder, "received"), "*", new EnumerationOptions { AttributesToSkip = 0 }));
    }

    [Fact]
    public async Task Copies_pass_through_a_device_in_the_middle()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await using var c = await Start("C");
        // B never called the others, so it can't tell them an address where they really are.
        await Pair(b, a); await Pair(b, c);
        await b.Sees(2); await a.Sees(1); await c.Sees(1);
        Assert.Equal(1, await a.Copy("через B"));
        Assert.Equal("A", (await c.Gets("через B")).From);
        var image = Bytes(3_000_000, i => i * 13 >> 5);
        Assert.Equal(1, await c.Node.CopyAsync(Clip.OfImage("image/png", image)));
        Assert.True((await a.Wait<Event.Received>("image", e => e.Apply && e.Clip.IsImage)).Clip.Content.AsSpan().SequenceEqual(image));
        // Nothing comes back to where it was made.
        Assert.Equal(1, await a.Copy("ещё"));
        await c.Gets("ещё");
        Assert.True((await a.Node.StatusAsync()).Devices.Single(d => d.Name == "C").Link == Link.Away);
        // Switched off on one side is switched off by whatever way.
        c.Node.Switch(a.Node.Key, false);
        await c.Until("off", s => s.Devices.Single(d => d.Name == "A").IsOff);
        await a.Copy("не для C");
        await b.Gets("не для C");
        await c.Copy("не для A");
        await b.Gets("не для A");
        await Task.Delay(500);
        Assert.Equal("не для C", (await a.Node.CurrentAsync())!.Text);
        Assert.Equal("не для A", (await c.Node.CurrentAsync())!.Text);
    }

    [Fact]
    public async Task A_limited_device_asks_before_sending_a_file()
    {
        await using var mac = await Start("Mac");
        await using var vps = await Start("vps", headless: true);
        await Pair(mac, vps);
        await mac.Sees(1); await vps.Sees(1);
        var path = Path.Combine(vps.Folder, "empty.log");
        await File.WriteAllBytesAsync(path, []);
        await vps.Node.SendFileAsync(mac.Node.Key, path);
        var asked = await mac.Wait<Event.File>("the question", e => e.Transfer.State == FileState.Asking);
        mac.Node.AllowFile(asked.Transfer.Id);
        Assert.Empty(await File.ReadAllBytesAsync((await mac.Wait<Event.File>("the file", e => e.Transfer.State == FileState.Done)).Transfer.Path!));
        await vps.Node.SendFileAsync(mac.Node.Key, path);
        asked = await mac.Wait<Event.File>("the question", e => e.Transfer.State == FileState.Asking);
        mac.Node.CancelFile(asked.Transfer.Id);
        await Task.Delay(300);
        Assert.Single(Directory.GetFiles(Path.Combine(mac.Folder, "received")));
    }

    [Fact]
    public async Task The_state_survives_and_a_foreign_one_is_dropped()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        b.Node.SetMode(Mode.Paused);
        await b.Stop();
        await b.Restart("B");
        var s = await b.Node.StatusAsync();
        Assert.True(s.IsPaused && s.Nets.Count == 1 && s.Devices.Single().Name == "A");
        if (!OperatingSystem.IsWindows()) Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, File.GetUnixFileMode(Path.Combine(b.Folder, "state", "state.json")));
        await b.Stop();
        File.Delete(Path.Combine(b.Folder, "state", "identity.json"));
        await b.Restart("B");
        s = await b.Node.StatusAsync();
        Assert.True(s.Nets.Count == 0 && s.Devices.Count == 0);
    }

    [Fact]
    public async Task Giving_up_while_nobody_answers()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        using var mute = new TcpListener(IPAddress.Loopback, 0);
        mute.Start();
        var invite = Network.Invite.Parse(await a.Invite())!;
        b.Node.Join((invite with { Port = ((IPEndPoint)mute.LocalEndpoint).Port }).Url);
        b.Node.Join(invite.Url);
        Assert.Equal(PairError.Busy, (await b.Wait<Event.PairingFailed>("busy")).Error);
        b.Node.ClosePairing(null);
        Assert.Equal(PairError.Declined, (await b.Wait<Event.PairingFailed>("the end")).Error);
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
    }

    /// <summary>A big picture is read while something else is copied, here or elsewhere: whatever was copied last wins, not what was ready last.</summary>
    [Fact]
    public async Task A_copy_has_its_place_from_the_moment_it_is_made()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1); await b.Sees(1);
        await a.Copy("раньше");
        await b.Gets("раньше");
        // B copies while A still reads
        var slow = a.Node.Copying();
        await Task.Delay(50); // not in the same millisecond
        await b.Copy("с B");
        await a.Gets("с B");
        Assert.Equal(0, await a.Node.CopyAsync(Clip.OfText("большая картинка"), copy: slow));
        Assert.Equal("с B", (await a.Node.CurrentAsync())!.Text);
        // It was only an echo: what was there before is current again
        var echo = a.Node.Copying();
        Assert.Null(await a.Node.CurrentAsync());
        a.Node.TakeBack(echo);
        Assert.Equal("с B", (await a.Node.CurrentAsync())!.Text);
        var good = a.Node.Copying();
        Assert.Equal(1, await a.Node.CopyAsync(Clip.OfText("с A"), copy: good));
        await b.Gets("с A");
        // For one device only: what was copied last stays that
        Assert.Equal(1, await a.Node.CopyAsync(Clip.OfText("только B"), [b.Node.Key]));
        await b.Gets("только B");
        Assert.Equal("с A", (await a.Node.CurrentAsync())!.Text);
        // Paused: nobody gets it, later either, and nothing older comes over it
        a.Node.SetMode(Mode.Paused);
        Assert.Equal(0, await a.Copy("в паузе"));
        Assert.Null(await a.Node.CurrentAsync());
        a.Node.SetMode(Mode.Auto);
        a.Node.Switch(b.Node.Key, false);
        await b.Sees(0);
        a.Node.Switch(b.Node.Key, true);
        await a.Sees(1); await b.Sees(1);
        await Task.Delay(300);
        Assert.Equal("только B", (await b.Node.CurrentAsync())!.Text);
    }

    [Fact]
    public async Task A_server_asks_again_or_needs_not()
    {
        await using var mac = await Start("Mac");
        await using var vps = await Start("vps", headless: true);
        await Pair(mac, vps);
        await mac.Sees(1); await vps.Sees(1);
        await mac.Copy("раз");
        await vps.Node.AskAsync();
        var key = (await mac.Wait<Event.Asked>("the question")).Key;
        mac.Node.Give(key, false);
        Assert.Equal("declined", (await vps.Wait<Event.Refused>("a refusal")).Why);
        await vps.Node.AskAsync();
        await mac.Wait<Event.Asked>("the question");
        mac.Node.Give(key, true, 10);
        await vps.Gets("раз");
        // For ten minutes it needn't ask
        await mac.Copy("два");
        await vps.Node.AskAsync();
        await vps.Gets("два");
        // Its own copy ends nothing here
        mac.Node.Give(key, false);
        await vps.Node.AskAsync();
        await mac.Wait<Event.Asked>("the question");
    }

    [Fact]
    public async Task The_first_refusal_is_not_the_last_word()
    {
        await using var mac = await Start("Mac");
        await using var pc = await Start("PC");
        await using var vps = await Start("vps", headless: true);
        await Pair(pc, mac);
        await mac.Sees(1); await pc.Sees(1);
        await Pair(vps, mac); // so the Mac knows where the server is, and can tell the PC
        await vps.Sees(2); await pc.Sees(2); await mac.Sees(2);
        await pc.Copy("есть");
        await mac.Gets("есть");
        await vps.Node.AskAsync();
        var one = await mac.Wait<Event.Asked>("the question");
        var two = await pc.Wait<Event.Asked>("the question");
        mac.Node.Give(one.Key, false);
        await Task.Delay(200);
        pc.Node.Give(two.Key, true);
        Assert.IsType<Event.Received>(await First());

        async Task<Event> First()
        {
            await foreach (var e in vps.Events.All()) if (e is Event.Received or Event.Refused) return e;
            throw new TimeoutException();
        }
    }

    [Fact]
    public async Task A_servers_file_allowed_while_it_is_away()
    {
        await using var mac = await Start("Mac");
        await using var vps = await Start("vps", headless: true);
        await Pair(mac, vps);
        await mac.Sees(1); await vps.Sees(1);
        var path = Path.Combine(vps.Folder, "a.log");
        await File.WriteAllTextAsync(path, "log");
        await vps.Node.SendFileAsync(mac.Node.Key, path);
        var id = (await mac.Wait<Event.File>("the question", e => e.Transfer.State == FileState.Asking)).Transfer.Id;
        mac.Node.Switch(vps.Node.Key, false);
        await vps.Sees(0);
        mac.Node.AllowFile(id);
        await mac.Wait<Event.File>("the waiting", e => e.Transfer.State == FileState.Waiting);
        mac.Node.Switch(vps.Node.Key, true);
        Assert.Equal("log", await File.ReadAllTextAsync((await mac.Wait<Event.File>("the file", e => e.Transfer.State == FileState.Done)).Transfer.Path!));
        // Out before it was answered: the question goes, too
        await vps.Node.SendFileAsync(mac.Node.Key, path);
        await mac.Wait<Event.File>("the question", e => e.Transfer.State == FileState.Asking);
        await mac.Node.RemoveAsync([vps.Node.Key]);
        await using var events = mac.Events.All().GetAsyncEnumerator();
        while (await events.MoveNextAsync().AsTask().WaitAsync(TimeSpan.FromSeconds(20)))
            if (events.Current is Event.File { Transfer: { State: FileState.Failed } t }) { Assert.Equal("the device was removed", t.Error); break; }
    }

    [Fact]
    public async Task The_usual_port_is_taken_back()
    {
        await using var a = await Start("A");
        var port = a.Node.Port;
        await a.Stop();
        using (var other = new TcpListener(IPAddress.Loopback, port) { ExclusiveAddressUse = true })
        {
            other.Start();
            await a.Restart("A");
            Assert.NotEqual(port, a.Node.Port);
            Assert.Contains($"\"port\": {port}", await File.ReadAllTextAsync(Path.Combine(a.Folder, "state", "state.json")));
        }
        for (var i = 0; a.Node.Port != port && i < 100; i++) await Task.Delay(100);
        Assert.Equal(port, a.Node.Port);
        using var tcp = new TcpClient();
        await tcp.ConnectAsync(IPAddress.Loopback, port);
    }

    [Fact]
    public async Task Silent_callers_make_room()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        var silent = new List<TcpClient>();
        for (var i = 0; i < 60; i++) { var c = new TcpClient(); await c.ConnectAsync(IPAddress.Loopback, a.Node.Port); silent.Add(c); }
        await Pair(a, b);
        await a.Sees(1);
        async Task<bool> IsClosed(TcpClient c) { try { return await c.GetStream().ReadAsync(new byte[1]).AsTask().WaitAsync(TimeSpan.FromSeconds(5)) == 0; } catch (IOException) { return true; } }
        Assert.True(await IsClosed(silent[0]));
        foreach (var c in silent) c.Dispose();
    }

    static async Task<SslStream> Raw(TestDevice to, SslClientAuthenticationOptions options)
    {
        var tcp = new TcpClient();
        await tcp.ConnectAsync(IPAddress.Loopback, to.Node.Port);
        var ssl = new SslStream(tcp.GetStream());
        options.TargetHost = "";
        options.RemoteCertificateValidationCallback = (_, _, _, _) => true;
        await ssl.AuthenticateAsClientAsync(options);
        return ssl;
    }

    /// In TLS 1.3 the client may think all is well before the server has looked at its certificate.
    static async Task Refused(Func<Task<SslStream>> connect) => await Assert.ThrowsAnyAsync<Exception>(async () =>
    {
        await using var s = await connect();
        await s.ReadExactlyAsync(new byte[1]).AsTask().WaitAsync(TimeSpan.FromSeconds(5));
    });

    [Fact]
    public async Task Only_tls_13_with_our_protocol_and_a_certificate()
    {
        await using var a = await Start("A");
        using var me = FileIdentity.Temporary();
        var certificate = SslStreamCertificateContext.Create(me.Certificate, null, offline: true);
        List<SslApplicationProtocol> ours = [new("syncliko/2")];
        // The right way first, so that the rest fails for the right reason: a stranger gets as far as asking.
        await using (var good = await Raw(a, new() { ApplicationProtocols = ours, ClientCertificateContext = certificate }))
        {
            Assert.Equal(SslProtocols.Tls13, good.SslProtocol);
            Assert.Equal(a.Node.Key, Key.OfSpki(Crypto.SpkiOf(good.RemoteCertificate!.GetRawCertData())));
            await good.WriteAsync(new NetState { Nets = [new() { Net = Hash.Random().ToString() }] }.Encode().Encode());
            var prefix = new byte[Frame.Prefix];
            await good.ReadExactlyAsync(prefix);
            Assert.Equal(0x7f, prefix[0]);
        }
        await Refused(() => Raw(a, new() { ApplicationProtocols = ours }));
        await Refused(() => Raw(a, new() { ClientCertificateContext = certificate }));
        await Refused(() => Raw(a, new() { ApplicationProtocols = [new("h2")], ClientCertificateContext = certificate }));
        await Refused(() => Raw(a, new() { ApplicationProtocols = ours, ClientCertificateContext = certificate, EnabledSslProtocols = SslProtocols.Tls12 }));
    }

    [Fact]
    public async Task Strangers_have_four_places_and_members_their_own()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        await Pair(a, b);
        await a.Sees(1);
        await b.Stop();
        await a.Sees(0);
        var strangers = new List<SslStream>();
        for (var i = 0; i < 6; i++)
        {
            using var me = FileIdentity.Temporary();
            strangers.Add(await Raw(a, new() { ApplicationProtocols = [new("syncliko/2")], ClientCertificateContext = SslStreamCertificateContext.Create(me.Certificate, null, offline: true) }));
        }
        var closed = strangers.Select(async s => { try { return await s.ReadAsync(new byte[1]) == 0; } catch (IOException) { return true; } }).ToList();
        await Task.Delay(1_000);
        Assert.Equal(2, closed.Count(t => t.IsCompleted));
        await b.Restart("B");
        await b.Sees(1);
        foreach (var s in strangers) await s.DisposeAsync();
    }

    [Fact]
    public async Task Another_device_at_the_address_is_hung_up_on()
    {
        await using var a = await Start("A");
        await using var b = await Start("B");
        var url = Network.Invite.Parse(await a.Invite())!;
        b.Node.Join((url with { Port = b.Node.Port }).Url);
        Assert.Equal(PairError.Unreachable, (await b.Wait<Event.PairingFailed>("a refusal")).Error);
    }
}
