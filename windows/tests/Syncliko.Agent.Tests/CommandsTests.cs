using System.Text;
using System.Text.Json.Nodes;
using Syncliko.Network;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>The command line against the service, over a real pipe, between two real devices.</summary>
public class CommandsTests
{
    static byte[] Utf8(string s) => Encoding.UTF8.GetBytes(s);

    [Fact]
    public async Task From_pairing_to_removal()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        Assert.Contains("No devices yet", await pc.Good("status"));
        await pc.Pair(mac);
        Assert.Matches(@"^PC, port \d+\nMac +windows +connected, added by PC\n$", await pc.Good("status"));
        Assert.Matches(@"^PC +windows +connected", await mac.Good("devices"));

        // Copy and paste
        Assert.Equal("""{"is":"sent","devices":1}""" + "\n", await pc.Good("copy --json", Utf8("привет\r\nмир")));
        await mac.Until("the clip", _ => mac.Node.CurrentAsync().Result?.Text == "привет\nмир");
        Assert.Equal("привет\nмир", await mac.Good("paste"));
        var clip = JsonNode.Parse(await mac.Good("paste --json"))!;
        Assert.Equal(("clip", "text", "PC", false), ((string)clip["is"]!, (string)clip["kind"]!, (string)clip["from"]!, (bool)clip["apply"]!));

        // On a terminal: nothing secret, no pictures, nothing that controls it
        await mac.Good("copy", Utf8("a\e[31mb"));
        await pc.Until("the clip", _ => pc.Node.CurrentAsync().Result?.Text == "a\e[31mb");
        Assert.Equal((0, "a\ufffd[31mb\n"), await pc.Do("paste", terminal: true) is var p ? (p.Code, p.Text) : default);
        Assert.Equal("a\ufffd[31mb", (await pc.Do("paste -n", terminal: true)).Text);
        await pc.Good("copy --secret", Utf8("hunter2"));
        Assert.Equal((7, ""), await pc.Do("paste", terminal: true) is var s ? (s.Code, s.Text) : default);
        Assert.Equal("hunter2\n", (await pc.Do("paste --reveal", terminal: true)).Text);
        var png = Pictures.ToPng(PicturesTests.Sample(300, 200));
        await pc.Good("copy --to mac", png);
        await mac.Until("the picture", _ => mac.Node.CurrentAsync().Result?.IsImage == true);
        Assert.Equal(7, (await mac.Do("paste", terminal: true)).Code);
        var pasted = mac.Open("paste", []);
        Assert.Equal(0, await pasted.Code);
        Assert.Equal(png, pasted.Printed);

        // What can't be copied
        Assert.Equal(2, (await pc.Do("copy")).Code);
        Assert.Equal((1, "syncliko: this is neither text nor a PNG or JPEG image; use `syncliko send` for files"), await pc.Do("copy", [0, 0xff, 0xfe]) is var n ? (n.Code, n.Said.Trim()) : default);
        Assert.Equal((1, "syncliko: more than 20 MB; use `syncliko send`"), await pc.Do("copy", new byte[Protocol.MaxClip + 5].Select(_ => (byte)'a').ToArray()) is var m ? (m.Code, m.Said.Trim()) : default);
        Assert.Equal(3, (await pc.Do("copy --to nobody", Utf8("x"))).Code);

        // Files
        var file = Path.Combine(pc.Folder, "отчёт.txt");
        await File.WriteAllTextAsync(file, "content");
        Assert.Contains("отчёт.txt: sent", (await pc.Do($"send {file} --to MAC")).Said);
        Assert.Equal("content", await File.ReadAllTextAsync(Path.Combine(mac.Received, "отчёт.txt")));
        Assert.Equal(("content", ""), Assert.Single(mac.Arrived)); // marked before anybody could open it
        Assert.Empty(pc.Arrived);
        Assert.Equal((1, "syncliko: no such file"), await pc.Do("send nothing.txt --to mac") is var f ? (f.Code, f.Said.Trim()) : default);
        Assert.Equal((3, "syncliko: no device called “vps”"), await pc.Do("send nothing.txt --to vps") is var v ? (v.Code, v.Said.Trim()) : default);

        // Pause
        await pc.Good("pause");
        Assert.Contains("PC, port " + pc.Node.Port + ", paused", await pc.Good("status"));
        Assert.Contains("paused there", await mac.Until("paused", x => x.Devices[0].Link == Link.Paused) is not null ? await mac.Good("devices") : "");
        await pc.Good("resume");

        // Out
        Assert.Equal(6, (await pc.Do("remove mac", Utf8("n\n"))).Code);
        Assert.Equal(2, (await pc.Do("remove")).Code);
        var removed = await pc.Do("remove mac", Utf8("y\n"));
        Assert.Equal((0, true), (removed.Code, removed.Said.Contains("Removed.")));
        Assert.Contains("No devices yet", await pc.Good("devices"));
        await mac.Until("out", x => x.Devices.Count == 0);
    }

    [Fact]
    public async Task Without_a_service()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        await using var alone = new Computer { Options = new(Port: 0, Name: "Alone", Discover: false) };
        Assert.Equal(3, (await alone.Do("copy", Utf8("x"))).Code); // no devices yet
        foreach (var c in new[] { "status", "watch", "pause", "resume", "allow x" }) Assert.Equal(4, (await alone.Do(c)).Code);
        Assert.Contains("No devices yet", await alone.Good("devices"));

        await pc.Pair(mac);
        await mac.Stop();
        // The command is the device for as long as it takes.
        await mac.Good("copy", Utf8("from a command"));
        await pc.Until("the clip", _ => pc.Node.CurrentAsync().Result?.Text == "from a command");
        await pc.Until("gone again", s => s.Devices.All(d => !d.IsConnected));
        // A big one is fetched only after it was announced
        var big = Utf8(new string('x', 6_000_000));
        await mac.Good("copy", big);
        Assert.Equal(big, (await pc.Node.CurrentAsync())!.Content);
        await pc.Until("gone again", s => s.Devices.All(d => !d.IsConnected));
        Assert.Equal((5, "syncliko: not connected: mac"), await pc.Do("copy --to mac", Utf8("x")) is var to ? (to.Code, to.Said.Trim()) : default);
        await pc.Good("copy", Utf8("for a command"));
        Assert.Equal("for a command", await mac.Good("paste"));
        await pc.Until("gone again", s => s.Devices.All(d => !d.IsConnected));
        await pc.Stop();
        Assert.Equal((5, "syncliko: none of your devices is connected"), await mac.Do("copy", Utf8("x")) is var n ? (n.Code, n.Said.Trim()) : default);
    }

    [Fact]
    public async Task Only_one_service()
    {
        await using var pc = await Computer.Start("PC");
        var f = await Assert.ThrowsAsync<Failure>(pc.Run);
        Assert.Equal((1, "Syncliko is running already"), (f.Code, f.Message));
        Assert.Contains("PC", await pc.Good("status")); // the first one is unharmed
        await pc.Stop();
        await pc.Run(); // and nothing of it is in the way afterwards
        Assert.Contains("PC", await pc.Good("status"));
    }

    [Fact]
    public async Task Declined()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        var (a, b) = (pc.Open("pair"), mac.Open("join"));
        await b.Type(Computer.Local(await a.Until("syncliko://")));
        await a.Until("Pair?");
        await b.Until("Pair?");
        await b.Type("");
        Assert.Equal(6, await b.Code);
        await a.Type("y");
        Assert.Equal(1, await a.Code);
        Assert.Contains("declined", a.Said);
        Assert.Equal((1, "syncliko: this isn't a Syncliko invite"), await mac.Do("join", Utf8("hello\n")) is var j ? (j.Code, j.Said.Trim()) : default);
    }

    [Fact]
    public async Task A_server_asks()
    {
        await using var pc = await Computer.Start("PC");
        await using var vps = await Computer.Start("vps", headless: true);
        await pc.Pair(vps);
        Assert.Contains("vps", await pc.Good("devices"));
        Assert.Contains(", server", await pc.Good("devices"));
        await pc.Good("copy", Utf8("for the server"));
        var watch = pc.Open("watch");
        await Task.Delay(300);
        var paste = vps.Open("paste");
        await watch.Until("\"asked\"");
        await pc.Good("allow vps");
        Assert.Equal(0, await paste.Code);
        Assert.Equal("for the server", paste.Text);
        // What it copies is offered, and named by nothing else
        await vps.Good("copy --to pc", Utf8("from the server"));
        var offered = JsonNode.Parse((await watch.Until("\"offered\"")).Split('\n').Last(x => x.Contains("offered")))!;
        Assert.Equal(("vps", "ZnJvbSB0aGUgc2VydmVy", null), ((string)offered["from"]!, (string)offered["data"]!, offered["apply"]));
        var refused = vps.Open("paste");
        await Task.Delay(300);
        await pc.Good("allow vps --no");
        Assert.Equal(6, await refused.Code);
        await pc.Stop();
        Assert.Equal((1, "syncliko: the service stopped"), (await watch.Code, watch.Said.Trim()));
    }

    /// <summary>What the user agrees to is what happens, whatever the other device asked for.</summary>
    [Theory]
    [InlineData("pair", true, true)]
    [InlineData("pair --full", true, false)]
    [InlineData("pair --limited", false, true)]
    public async Task Says_what_the_new_device_gets(string how, bool headless, bool limited)
    {
        await using var pc = await Computer.Start("PC");
        await using var other = await Computer.Start("other", headless);
        var (a, b) = (pc.Open(how), other.Open("join"));
        await b.Type(Computer.Local(await a.Until("syncliko://")));
        Assert.Contains(limited ? "It joins as a server" : "passwords included", await a.Until("Pair?"));
        await b.Until("Pair?");
        await a.Type("y");
        await b.Type("y");
        Assert.Equal((0, 0), (await a.Code, await b.Code));
        Assert.Equal(limited, Assert.Single((await pc.Sees(1)).Devices).IsLimited);
    }

    [Fact]
    public async Task Lines_that_make_no_sense()
    {
        await using var pc = await Computer.Start("PC");
        await using var lines = new Lines((await pc.Machine.Connect())!);
        async Task<Answer> Ask(string line) { await lines.Say(Utf8(line + "\n")); return Answer.Parse((await lines.Next())!); }
        Assert.Equal("badRequest", Assert.IsType<Answer.Failed>(await Ask("hello")).Code);
        Assert.Equal("badRequest", Assert.IsType<Answer.Failed>(await Ask("""{"do":"answer","yes":true}""")).Code);
        Assert.Equal("badRequest", Assert.IsType<Answer.Failed>(await Ask("""{"do":"copy","data":"?"}""")).Code);
        Assert.Equal("noDevice", Assert.IsType<Answer.Failed>(await Ask("""{"do":"switch","key":"x","on":true}""")).Code);
        Assert.Equal("nobody", Assert.IsType<Answer.Failed>(await Ask("""{"do":"paste"}""")).Code);
        Assert.Equal("refused", Assert.IsType<Answer.Failed>(await Ask("""{"do":"adopt","keys":["AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]}""")).Code);
        Assert.IsType<Answer.Status>(await Ask("""  {"do":"status"}"""));
    }

    /// <summary>The code must not outlive the window that shows it.</summary>
    [Fact]
    public async Task Whoever_goes_closes_the_pairing()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");
        string invite;
        await using (var lines = new Lines((await pc.Machine.Connect())!))
        {
            await lines.Say(new Request.Pair().ToLine());
            invite = Computer.Local(Assert.IsType<Answer.Invite>(Answer.Parse((await lines.Next())!)).Url);
        }
        await Task.Delay(300);
        Assert.Equal(1, (await mac.Do("join", Utf8(invite + "\n"))).Code);
    }

    [Fact]
    public void Which_device()
    {
        static DeviceInfo D(string key, string name) => new(key, name, "", "away", false, 0, true, true, []);
        DeviceInfo[] all = [D("AAAA1", "Pixel"), D("AAAA2", "Pixel 9"), D("BBBB3", "Макбук")];
        Assert.Equal("AAAA1", Service.Find(all, "pixel").Key);
        Assert.Equal("AAAA2", Service.Find(all, "xel 9").Key);
        Assert.Equal("BBBB3", Service.Find(all, "МАК").Key);
        Assert.Equal("BBBB3", Service.Find(all, "BBBB").Key);
        Assert.Contains("several", Assert.Throws<Failure>(() => Service.Find(all, "AAAA")).Message);
        Assert.Contains("no device", Assert.Throws<Failure>(() => Service.Find(all, "BBB")).Message);
    }

    [Fact]
    public void The_code_for_a_terminal()
    {
        var rows = Commands.Qr("syncliko://pair/ABC").TrimEnd('\n').Split('\n');
        Assert.All(rows, r => Assert.EndsWith("\e[0m", r));
        Assert.Single(rows.Select(r => r.Length).Distinct());
        // Three light modules on every side, or a camera doesn't find it
        Assert.Matches("^ +$", rows[0][("\e[38;2;0;0;0;48;2;255;255;255m".Length)..^"\e[0m".Length]);
    }
}
