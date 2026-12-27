using System.Diagnostics;
using System.Text.Json.Nodes;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>Needs the Linux version: SYNCLIKO_REFERENCE is the path of its `syncliko`. Skipped without it.</summary>
public sealed class ReferenceFactAttribute : FactAttribute
{
    public static readonly string? Program = Environment.GetEnvironmentVariable("SYNCLIKO_REFERENCE");
    public ReferenceFactAttribute() { if (Program is null || OperatingSystem.IsWindows()) Skip = "SYNCLIKO_REFERENCE doesn't name the Linux version of syncliko"; }
}

/// <summary>The same lines on the pipe: the reference's command line against our service, and ours against its.</summary>
public class ReferenceTests
{
    static ProcessStartInfo Command(Computer c, string line)
    {
        var p = new ProcessStartInfo(ReferenceFactAttribute.Program!, line.Split(' ')) { RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        (p.Environment["SYNCLIKO_HOME"], p.Environment["SYNCLIKO_RECEIVED"], p.Environment["HOME"], p.Environment["WAYLAND_DISPLAY"]) = (c.Folder, c.Received, c.Folder, "none");
        return p;
    }

    static async Task<(int Code, string Text, string Said)> Theirs(Computer c, string line, string input = "")
    {
        using var p = Process.Start(Command(c, line))!;
        await p.StandardInput.WriteAsync(input);
        p.StandardInput.Close();
        var (text, said) = (p.StandardOutput.ReadToEndAsync(), p.StandardError.ReadToEndAsync());
        await p.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(60));
        return (p.ExitCode, await text, await said);
    }

    [ReferenceFact]
    public async Task Its_command_line_with_our_service()
    {
        await using var pc = await Computer.Start("PC");
        await using var mac = await Computer.Start("Mac");

        using (var pair = Process.Start(Command(pc, "pair"))!)
        {
            var invite = Computer.Local((await pair.StandardOutput.ReadLineAsync())!);
            var join = mac.Open("join");
            await join.Type(invite);
            await join.Until("Pair?");
            await pair.StandardInput.WriteLineAsync("y");
            await join.Type("y");
            Assert.Equal(0, await join.Code);
            await pair.WaitForExitAsync().WaitAsync(TimeSpan.FromSeconds(30));
            Assert.Equal(0, pair.ExitCode);
        }
        await pc.Sees(1);

        var status = await Theirs(pc, "status");
        Assert.Equal((0, await pc.Good("status")), (status.Code, status.Text));
        var devices = await Theirs(pc, "devices --json");
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(await pc.Good("devices --json")), JsonNode.Parse(devices.Text)), devices.Text);
        Assert.Equal(0, (await Theirs(pc, "copy", "theirs")).Code);
        await mac.Until("the clip", _ => mac.Node.CurrentAsync().Result?.Text == "theirs");
        Assert.Equal((0, "theirs"), await Theirs(mac, "paste") is var p ? (p.Code, p.Text) : default);
        var file = Path.Combine(pc.Folder, "a.txt");
        await File.WriteAllTextAsync(file, "file");
        Assert.Equal(0, (await Theirs(pc, $"send {file} --to mac")).Code);
        Assert.Equal("file", await File.ReadAllTextAsync(Path.Combine(mac.Received, "a.txt")));
        foreach (var (line, code) in new[] { ("send a --to vps", 3), ("pause", 0), ("resume", 0), ("adopt AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", 1), ("run --port 0", 1) })
        {
            var (t, o) = (await Theirs(pc, line), line.StartsWith("run") ? (code, "", "") : await pc.Do(line));
            Assert.Equal((code, code), (t.Code, o.Item1));
            if (code != 0 && !line.StartsWith("run")) Assert.Equal(t.Said, o.Item2);
        }
        Assert.Equal(0, (await Theirs(pc, "remove mac --yes")).Code);
        await mac.Until("out", s => s.Devices.Count == 0);
    }

    [ReferenceFact]
    public async Task Our_command_line_with_its_service()
    {
        await using var pc = await Computer.Start("PC");
        await using var linux = new Computer();
        using var service = Process.Start(Command(linux, "run --no-discovery --name Linux --port 0"))!;
        try
        {
            for (var i = 0; i < 200 && !File.Exists(linux.Socket); i++) await Task.Delay(50);
            var (a, b) = (linux.Open("pair --full"), pc.Open("join"));
            await b.Type(Computer.Local(await a.Until("syncliko://")));
            await a.Until("Pair?");
            await b.Until("Pair?");
            await a.Type("y");
            await b.Type("y");
            Assert.Equal((0, 0), (await a.Code, await b.Code));
            await pc.Sees(1);
            Assert.Matches(@"^Linux, port \d+\nPC +windows +connected\n$", (await linux.Good("status")).Replace(", added by Linux", ""));
            await linux.Good("copy", "ours"u8.ToArray());
            await pc.Until("the clip", _ => pc.Node.CurrentAsync().Result?.Text == "ours");
            await pc.Good("copy", "back"u8.ToArray());
            await Task.Delay(300);
            Assert.Equal("back", await linux.Good("paste"));
            Assert.Equal(3, (await linux.Do("send a --to vps")).Code);
            await linux.Good("remove pc -y");
            await pc.Until("out", s => s.Devices.Count == 0);
        }
        finally { service.Kill(); await service.WaitForExitAsync(); }
    }
}
