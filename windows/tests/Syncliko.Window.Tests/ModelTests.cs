using System.Text.Json.Nodes;
using Syncliko.Client;

public class ModelTests
{
    static string Device(string key, string name, string more = "", string state = "connected") =>
        $$"""{"key":"{{key}}","name":"{{name}}","os":"linux","state":"{{state}}","limited":false,"seen":0,"on":true,"informed":true,"networks":[]{{more}}}""";

    static string Status(string devices, string orphans = "", bool paused = false) =>
        $$"""{"is":"status","key":"me","name":"PC","port":47833,"paused":{{(paused ? "true" : "false")}},"limited":false,"networks":[],"devices":[{{devices}}],"orphans":[{{orphans}}]}""";

    static readonly TimeSpan Fast = TimeSpan.FromMilliseconds(20);

    static void With(Func<FakeAgent, FakeUi, MainModel, Task> test) => OneThread.Run(async () =>
    {
        Texts.Russian = false;
        await using var agent = new FakeAgent();
        var ui = new FakeUi();
        var m = new MainModel(agent.Client(), ui) { Second = Fast };
        using var stop = new CancellationTokenSource();
        var following = m.Follow(stop.Token);
        await OneThread.Until(() => m.IsRunning);
        await test(agent, ui, m);
        stop.Cancel();
        await following.ContinueWith(_ => { }, TaskScheduler.Default);
    });

    [Fact]
    public void FollowsTheAgent() => With(async (agent, _, m) =>
    {
        Assert.True(m.IsEmpty);
        Assert.Equal("This device: PC", m.ThisDevice);
        agent.Status = Status($"{Device("a", "Mac")},{Device("b", "Pixel", state: "paused")}", paused: true);
        await agent.Event("""{"is":"changed"}""");
        await OneThread.Until(() => m.IsList);
        Assert.Equal(["Mac, Connected", "Pixel, Paused there"], m.Devices.Select(d => $"{d.Name}, {d.Note}"));
        Assert.True(m.Paused && m.ShowsPaused);
        Assert.True(m.Devices[0].IsConnected);
        Assert.False(m.Devices[1].IsConnected);

        // A row stays the same object, wherever it moves.
        var mac = m.Devices[0];
        agent.Status = Status($"{Device("c", "Fedora")},{Device("a", "Mac 2")}", Device("o", "X", ""","addedBy":"Pixel" """));
        await agent.Event("""{"is":"joined","name":"Fedora","by":"Mac"}""");
        await OneThread.Until(() => m.Devices.Count == 2 && m.Devices[0].Name == "Fedora");
        Assert.Same(mac, m.Devices[1]);
        Assert.Equal("Mac 2", mac.Name);
        Assert.Equal(("X", "added by Pixel"), (m.Orphans.Single().Name, m.Orphans.Single().Note));
    });

    [Fact]
    public void AStoppedAgentStaysStoppedUntilAsked() => OneThread.Run(async () =>
    {
        Texts.Russian = false;
        var starts = 0;
        var name = $"syncliko-test-{Guid.NewGuid():N}";
        var m = new MainModel(new AgentClient(new AgentPipe(name, () => { starts++; return false; }, 3, 10).Connect), new FakeUi()) { Second = Fast };
        using var stop = new CancellationTokenSource();
        var following = m.Follow(stop.Token);
        await OneThread.Until(() => m.IsStopped);
        Assert.Equal(Texts.AgentDoesNotStart, m.Stopped);
        await Task.Delay(600);
        Assert.Equal(1, starts);
        Assert.Equal(Texts.AgentDoesNotStart, m.Stopped);
        m.TryAgain();
        await OneThread.Until(() => m.IsStarting);
        await OneThread.Until(() => starts == 2 && m.IsStopped);
        stop.Cancel();
        await following.ContinueWith(_ => { }, TaskScheduler.Default);
    });

    [Fact]
    public void Files() => With(async (agent, ui, m) =>
    {
        static string File(string id, string state, string more) => $$"""{"is":"file","id":"{{id}}","peer":"a","peerName":"Mac","name":"a.zip","state":"{{state}}",{{more}}}""";
        await agent.Event(File("1", "asking", "\"size\":1000,\"bytes\":0,\"sending\":false,\"path\":null,\"error\":null"));
        await OneThread.Until(() => m.HasFiles);
        Assert.True(m.IsList); // also without devices
        var f = m.Files[0];
        Assert.True(f.CanAccept && f.CanCancel && !f.CanShow);
        f.Accept();
        await OneThread.Until(() => agent.Asked.Contains("""{"do":"allowFile","id":"1"}"""));
        await agent.Event(File("1", "moving", "\"size\":1000,\"bytes\":999,\"sending\":false,\"path\":null,\"error\":null"));
        await OneThread.Until(() => f.IsMoving);
        Assert.Equal("99 %", f.Note);
        await agent.Event(File("1", "done", "\"size\":1000,\"bytes\":1000,\"sending\":false,\"path\":\"C:\\\\a.zip\",\"error\":null"));
        await OneThread.Until(() => f.CanShow);
        Assert.Equal(("a.zip", "From Mac"), (f.Name, f.Note));
        f.Show();
        Assert.Equal(@"C:\a.zip", ui.Shown);

        for (var i = 2; i < 30; i++) await agent.Event(File($"{i}", i == 5 ? "moving" : "failed", "\"size\":null,\"bytes\":2048,\"sending\":true,\"path\":null,\"error\":\"cancelled\""));
        await OneThread.Until(() => m.Files[0].Id == "29");
        Assert.Equal(20, m.Files.Count);
        var moving = m.Files.Single(x => x.Id == "5"); // never dropped while it moves
        Assert.True(moving.IsEndUnknown);
        Assert.Equal("2 KB", moving.Note);
        Assert.Equal("Failed: cancelled", m.Files[0].Note);
    });

    [Fact]
    public void FilesFromBefore() => OneThread.Run(async () =>
    {
        Texts.Russian = false;
        await using var agent = new FakeAgent { Files = """{"is":"files","files":[{"id":"2","peer":"a","peerName":"Mac","name":"b.zip","sending":true,"state":"failed","path":"C:\\b","error":"interrupted","bytes":1},{"id":"1","peer":"a","peerName":"Mac","name":"a.txt","sending":true,"state":"preparing","bytes":0}]}""" };
        var m = new MainModel(agent.Client(), new FakeUi()) { Second = Fast };
        using var stop = new CancellationTokenSource();
        var following = m.Follow(stop.Token);
        await OneThread.Until(() => m.HasFiles && m.IsList);
        Assert.Equal(["b.zip: Failed: transfer", "a.txt: Packing the folder…"], m.Files.Select(f => $"{f.Name}: {f.Note.Replace("interrupted", "transfer")}"));
        Assert.True(m.Files[0].CanSendAgain && !m.Files[0].CanShow && !m.Files[0].CanCancel);
        Assert.True(m.Files[1].CanCancel && !m.Files[1].CanSendAgain && !m.CanClear);
        agent.Files = """{"is":"files","files":[]}""";
        m.Files[0].SendAgain();
        await OneThread.Until(() => !m.HasFiles);
        Assert.Equal(["""{"do":"send","path":"C:\\b","to":"a"}""", """{"do":"forgetFiles","ids":["2"]}"""], agent.Asked);
        stop.Cancel();
        await following.ContinueWith(_ => { }, TaskScheduler.Default);
    });

    [Fact]
    public void SendAndSwitch() => With(async (agent, ui, m) =>
    {
        agent.Status = Status(Device("a", "Mac"));
        await agent.Event("""{"is":"changed"}""");
        await OneThread.Until(() => m.HasDevices);
        ui.Files = [@"C:\1", @"C:\2"];
        m.Devices[0].SendFiles();
        await OneThread.Until(() => agent.Asked.Count == 2);
        Assert.Equal("""{"do":"send","path":"C:\\2","to":"a"}""", agent.Asked.Last());
        ui.Folder = @"C:\Folder";
        m.Devices[0].SendFolder();
        await OneThread.Until(() => agent.Asked.Last() == """{"do":"send","path":"C:\\Folder","to":"a"}""");
        m.Devices[0].Switch();
        await OneThread.Until(() => agent.Asked.Last() == """{"do":"switch","key":"a","on":false}""");
        agent.Answer = _ => ["""{"is":"error","code":"refused","message":"cannot"}"""];
        var raised = 0;
        m.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(m.Paused)) raised++; };
        m.TogglePause();
        await OneThread.Until(() => m.NoticeOpen);
        Assert.True(m.NoticeIsError);
        Assert.Equal("Cannot", m.Notice);
        await OneThread.Until(() => raised > 0); // so the button goes back
    });

    [Fact]
    public void Sold() => With(async (agent, ui, m) =>
    {
        agent.Status = Status($"{Device("a", "Mac")},{Device("b", "Pixel")}");
        await agent.Event("""{"is":"changed"}""");
        await OneThread.Until(() => m.HasDevices);
        agent.Answer = _ => { agent.Status = Status(Device("a", "Mac").Replace("\"informed\":true", "\"informed\":false")); return ["""{"is":"ok"}"""]; };
        m.Devices[1].Remove();
        await OneThread.Until(() => m.NoticeOpen);
        Assert.Equal("""{"do":"remove","keys":["b"]}""", agent.Asked.Single());
        Assert.Equal("Removed. Still to hear of it: Mac", m.Notice);
        Assert.Equal([Texts.VerifyRemove], ui.Reasons);
        await OneThread.Until(() => !m.NoticeOpen); // it is no error, so it goes by itself
    });

    [Fact]
    public void LostAsksAboutWhatItHadAdded() => With(async (agent, ui, m) =>
    {
        agent.Status = Status($"{Device("p", "Pixel")},{Device("a", "Mac")},{Device("x", "Laptop", ""","addedBy":"Pixel" """)},{Device("y", "Tablet", ""","addedBy":"Mac" """)},{Device("z", "Watch", ""","addedBy":"Laptop" """)}");
        await agent.Event("""{"is":"changed"}""");
        await OneThread.Until(() => m.HasDevices);
        ui.How = Removal.Lost;

        ui.MineYes = false;
        m.Devices[0].Remove();
        await OneThread.Until(() => ui.Offered.Count > 0);
        Assert.Equal([("Mac", "", true), ("Laptop", "added by Pixel", false), ("Tablet", "added by Mac", true), ("Watch", "added by Laptop", false)], ui.Offered);
        ui.MineYes = true;
        ui.Verified = false;
        m.Devices[0].Remove();
        await OneThread.Until(() => ui.Reasons.Count > 0);
        await Task.Delay(100);
        Assert.Empty(agent.Asked); // neither cancelled nor unverified

        ui.Verified = true;
        m.Devices[0].Remove();
        await OneThread.Until(() => !agent.Asked.IsEmpty);
        Assert.Equal("""{"do":"remove","keys":["p","x","z"]}""", agent.Asked.Single());
    });

    [Fact]
    public void LeavingNeedsAYes() => With(async (agent, ui, m) =>
    {
        ui.Yes = false;
        Assert.False(await m.Leave());
        Assert.False(await m.StartOver());
        Assert.Empty(agent.Asked);
        ui.Yes = true;
        Assert.True(await m.Leave());
        Assert.True(await m.StartOver());
        Assert.Equal(["""{"do":"leave"}""", """{"do":"startOver"}"""], agent.Asked);
    });

    sealed class Registry(bool works) : IAutostart { public bool IsOn { get; private set; } public bool Set(bool on) { if (works) IsOn = on; return works; } }

    [Fact]
    public void Autostart() => With((_, ui, m) =>
    {
        var s = new SettingsModel(m, new Registry(true), UpdatesTests.None, ui) { Autostart = true };
        Assert.True(s.Autostart);
        Assert.Equal("Version 0.6.0", s.Version);
        s = new SettingsModel(m, new Registry(false), UpdatesTests.None, ui);
        var raised = 0;
        s.PropertyChanged += (_, _) => raised++;
        s.Autostart = true;
        Assert.False(s.Autostart);
        Assert.Equal(1, raised);
        Assert.Equal(Texts.AutostartFailed, m.Notice);
        return Task.CompletedTask;
    });

    [Fact]
    public void UpdatesInTheSettings() => With(async (_, ui, m) =>
    {
        var releases = """[{"tag_name":"v0.8.0","assets":[{"name":"x.exe"}]}]""";
        var u = new Updates(new UpdatesTests.Memory(), "0.7.0", "x.exe", async _ => { await Task.Delay(20); return releases is null ? throw new HttpRequestException() : System.Text.Encoding.UTF8.GetBytes(releases); });
        var s = new SettingsModel(m, new Registry(true), u, ui);
        Assert.Equal((Texts.NotChecked, false, true), (s.UpdateState, s.HasUpdate, s.ChecksForUpdates));
        var states = new List<string>();
        s.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(s.UpdateState)) states.Add(s.UpdateState); };
        await Task.WhenAll(s.Check(), s.Check()); // pressed twice
        Assert.Equal([Texts.Checking, "Version 0.8.0 is available"], states);
        Assert.True(s.HasUpdate);
        s.Download();
        Assert.Equal("https://github.com/kdanet/syncliko/releases/tag/v0.8.0", ui.Page?.AbsoluteUri);
        // Without a connection what is known stays
        releases = null;
        await s.Check();
        Assert.Equal("Version 0.8.0 is available", s.UpdateState);
        releases = "[]";
        await s.Check();
        Assert.Equal((Texts.UpToDate, false), (s.UpdateState, s.HasUpdate));
        releases = null;
        await s.Check();
        Assert.Equal(Texts.CheckFailed, s.UpdateState);
        s.ChecksForUpdates = false;
        Assert.False(u.Memory.Automatic);
    });

    // Pairing

    static void Pairing(Func<FakeAgent, FakeUi, PairModel, Task> test) => OneThread.Run(async () =>
    {
        Texts.Russian = false;
        await using var agent = new FakeAgent();
        var ui = new FakeUi();
        await test(agent, ui, new PairModel(agent.Client(), ui) { Second = Fast });
    });

    const string Compare = """{"is":"compare","digits":"482 913","name":"Pixel","os":"android","devices":3,"adds":true,"limited":false}""";

    [Fact]
    public void ACodeFromStartToEnd() => Pairing(async (agent, ui, p) =>
    {
        agent.Answer = a => (string?)a["do"] == "pair" ? ["""{"is":"invite","url":"syncliko://pair/ABC234"}""", Compare] : ["""{"is":"done","name":"Pixel"}"""];
        var steps = new List<Step>();
        p.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(p.Step)) { steps.Add(p.Step); if (p.IsCode) { Assert.Equal(25, p.CodeSize); Assert.StartsWith("F1 M0,0", p.Code); p.CopyInvite(); Assert.Equal("Copied", p.CopyText); } } };
        p.ShowCode();
        await OneThread.Until(() => p.IsCompare);
        Assert.Equal("syncliko://pair/ABC234", ui.Copied);
        Assert.Equal(("The same code on Pixel?", "3 devices will share the clipboard, passwords included.", "482 913", "4 8 2 9 1 3"), (p.Title, p.Body, p.Digits, p.SpokenDigits));
        p.Accept();
        await OneThread.Until(() => p.IsFinished);
        Assert.Equal("Paired with Pixel", p.Title);
        Assert.Equal([Step.Busy, Step.Code, Step.Compare, Step.Busy, Step.Finished], steps);
        Assert.False(p.Back()); // the page may go
        Assert.Equal([Texts.VerifyPair], ui.Reasons);
        Assert.Equal(["""{"do":"pair","nearby":false}""", """{"do":"answer","yes":true}"""], agent.Asked);
    });

    [Fact]
    public void BackCancels() => Pairing(async (agent, _, p) =>
    {
        agent.Answer = _ => ["""{"is":"invite","url":""}"""];
        Assert.False(p.Back());
        p.WaitNearby();
        await OneThread.Until(() => p.Title == Texts.WaitTitle);
        Assert.True(p.Back());
        Assert.True(p.IsWays);
        await OneThread.Until(() => agent.Left == 1);
        // Two in a row: only the second one counts.
        p.WaitNearby();
        p.ShowCode();
        await OneThread.Until(() => p.Title == Texts.WaitTitle);
        await OneThread.Until(() => agent.Left == 2);
        Assert.True(p.IsBusy);
    });

    [Fact]
    public void DecliningIsNoFailure() => Pairing(async (agent, _, p) =>
    {
        agent.Answer = a => (string?)a["do"] == "join" ? [Compare] : ["""{"is":"error","code":"pairing","message":"declined on the other device"}"""];
        p.PasteInvite();
        Assert.False(p.CanJoin);
        p.InviteText = "  syncliko://pair/ABC \r\n";
        Assert.True(p.CanJoin);
        p.JoinInvite();
        await OneThread.Until(() => p.IsCompare);
        p.Decline();
        Assert.True(p.IsWays);
        await OneThread.Until(() => agent.Left == 1);
        Assert.True(p.IsWays);
        Assert.Equal(["""{"do":"join","invite":"syncliko://pair/ABC"}""", """{"do":"answer","yes":false}"""], agent.Asked);
    });

    [Fact]
    public void Failures() => Pairing(async (agent, ui, p) =>
    {
        agent.Answer = _ => ["""{"is":"error","code":"pairing","message":"the code has expired or was used already"}"""];
        p.ShowCode();
        await OneThread.Until(() => p.IsFailed);
        Assert.Equal("The code has expired or was used already.", p.Body);
        p.StartAgain();
        agent.Answer = _ => null; // the agent goes away
        p.ShowCode();
        await OneThread.Until(() => p.IsFailed);
        Assert.Equal(Texts.AgentStopped, p.Body);

        // Without Windows Hello's yes nothing is answered.
        ui.Verified = false;
        agent.Answer = _ => [Compare];
        p.ShowCode();
        await OneThread.Until(() => p.IsCompare);
        p.Accept();
        await Task.Delay(100);
        Assert.True(p.IsCompare);
        Assert.DoesNotContain(agent.Asked, a => a.Contains("answer"));
    });

    [Fact]
    public void FindsComputersNearby() => Pairing(async (agent, _, p) =>
    {
        var n = 0;
        agent.Answer = a => (string?)a["do"] == "nearby" ? [n++ == 0 ? """{"is":"nearby","devices":[["k","Mac"]]}""" : """{"is":"nearby","devices":[["k","Mac"],["f","Fedora"]]}"""] : [Compare];
        p.FindNearby();
        await OneThread.Until(() => p.Found.Count == 2);
        Assert.Equal(["Mac", "Fedora"], p.Found.Select(f => f.Name));
        p.Found[1].Join();
        await OneThread.Until(() => p.IsCompare);
        Assert.Contains("""{"do":"join","key":"f"}""", agent.Asked);
        await Task.Delay(100);
        var asked = agent.Asked.Count;
        await Task.Delay(100);
        Assert.Equal(asked, agent.Asked.Count); // and stops looking
    });
}
