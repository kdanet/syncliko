using System.Text;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>Our node and the Linux version, over TCP and TLS on this machine.</summary>
public class InteropTests
{
    static Task<TestDevice> Ours(string name = "Windows", bool headless = false) => TestDevice.Start(name, headless, everywhere: true);

    static async Task<(TestDevice, Reference)> Paired(bool referenceInvites)
    {
        var (ours, theirs) = (await Ours(), await Reference.Start("Linux"));
        await theirs.Pair(ours, referenceInvites);
        await ours.Sees(1); await theirs.Sees(1);
        return (ours, theirs);
    }

    static async Task TextAndImages(TestDevice ours, Reference theirs)
    {
        Assert.Equal(1, await ours.Copy("привет\r\nиз Windows"));
        await theirs.Gets("привет\nиз Windows");
        Assert.Equal(1, (int)(await theirs.Copy("и обратно 👋"))["devices"]!);
        var got = await ours.Gets("и обратно 👋");
        Assert.Equal(("Linux", false), (got.From, got.Clip.Header.Sensitive));
        await theirs.Copy("https://a.example/?q=1");
        Assert.Equal("url", (await ours.Gets("https://a.example/?q=1")).Clip.Header.Kind);

        var image = TestDevice.Bytes(5_000_000, i => i * 7 >> 3);
        var id = Clip.OfImage("image/png", image, secret: true);
        await ours.Node.CopyAsync(id);
        var there = await theirs.Event("clip", e => (string)e["kind"]! == "image");
        Assert.True((bool)there["apply"]! && (bool)there["secret"]! && Convert.FromBase64String((string)there["data"]!).AsSpan().SequenceEqual(image));
        await ours.Wait<Event.Delivered>("the confirmation", e => e.Id == id.Header.Id && e.To == "Linux");
        Array.Reverse(image);
        await theirs.Copy(image, "image/jpeg");
        var here = await ours.Wait<Event.Received>("image", e => e.Clip.IsImage);
        Assert.True(here.Apply && here.Clip.Header.Mime == "image/jpeg" && here.Clip.Content.AsSpan().SequenceEqual(image));
        await theirs.Event("delivered", e => (string)e["to"]! == "Windows");
    }

    [ReferenceFact]
    public async Task The_reference_invites()
    {
        var (ours, theirs) = await Paired(referenceInvites: true);
        await using var _ = ours; await using var __ = theirs;
        Assert.Null((await ours.Node.StatusAsync()).Devices.Single().AddedBy); // it started the network
        await TextAndImages(ours, theirs);
    }

    [ReferenceFact]
    public async Task The_reference_joins()
    {
        var (ours, theirs) = await Paired(referenceInvites: false);
        await using var _ = ours; await using var __ = theirs;
        Assert.Equal("Windows", (await ours.Node.StatusAsync()).Devices.Single().AddedBy);
        await TextAndImages(ours, theirs);
    }

    [ReferenceFact]
    public async Task Files_both_ways_with_a_break()
    {
        var (ours, theirs) = await Paired(referenceInvites: true);
        await using var _ = ours; await using var __ = theirs;
        var content = TestDevice.Bytes(40_000_000, i => i ^ i >> 9);
        async Task Break()
        {
            ours.Node.Switch(theirs.Key, false);
            await ours.Sees(0);
            ours.Node.Switch(theirs.Key, true);
        }

        var path = Path.Combine(ours.Folder, "отчёт: 1.bin");
        await File.WriteAllBytesAsync(path, content);
        await ours.Node.SendFileAsync(theirs.Key, path);
        await ours.Wait<Event.File>("a part", e => e.Transfer.Bytes > 3_000_000);
        await Break();
        var resumed = await ours.Wait<Event.File>("the rest", e => e.Transfer is { State: FileState.Moving, Bytes: > 3_000_000 });
        Assert.InRange(resumed.Transfer.Bytes, 3_000_000, content.Length);
        var done = await theirs.Event("file", e => (string)e["state"]! == "done");
        Assert.Equal("отчёт_ 1.bin", Path.GetFileName((string)done["path"]!));
        Assert.True((await File.ReadAllBytesAsync((string)done["path"]!)).AsSpan().SequenceEqual(content));
        await ours.Wait<Event.File>("the confirmation", e => e.Transfer.State == FileState.Done);

        Array.Reverse(content);
        path = Path.Combine(theirs.Folder, "back.tar.gz");
        await File.WriteAllBytesAsync(path, content);
        await theirs.Ask(new() { ["do"] = "send", ["path"] = path, ["to"] = "Windows" }, "transfer");
        await ours.Wait<Event.File>("a part", e => !e.Transfer.Sending && e.Transfer.Bytes > 3_000_000);
        await Break();
        var here = await ours.Wait<Event.File>("the file", e => !e.Transfer.Sending && e.Transfer.State == FileState.Done);
        Assert.Equal("back.tar.gz", Path.GetFileName(here.Transfer.Path));
        Assert.True((await File.ReadAllBytesAsync(here.Transfer.Path!)).AsSpan().SequenceEqual(content));
        await theirs.Event("file", e => (bool)e["sending"]! && (string)e["state"]! == "done");
    }

    [ReferenceFact]
    public async Task Removed_by_us_and_by_the_reference()
    {
        var (ours, theirs) = await Paired(referenceInvites: true);
        await using var _ = ours; await using var __ = theirs;
        // Though it started the network.
        Assert.Null(await ours.Node.RemoveAsync([theirs.Key]));
        Assert.Equal("Windows", (string)(await theirs.Event("removed"))["by"]!);
        await theirs.Sees(0);
        Assert.Empty((await ours.Node.StatusAsync()).Devices);
        Assert.Equal(0, await ours.Copy("ушло мимо"));
        // Paired again, and now the other way round.
        await theirs.Pair(ours, invites: false);
        await ours.Sees(1); await theirs.Sees(1);
        await theirs.Copy("снова вместе");
        await ours.Gets("снова вместе");
        await theirs.Ask(new() { ["do"] = "remove", ["keys"] = new System.Text.Json.Nodes.JsonArray(ours.Node.Key.ToString()) }, "ok");
        Assert.Equal("Linux", (await ours.Wait<Event.Removed>("the news")).By);
        Assert.Empty((await ours.Node.StatusAsync()).Nets);
    }

    [ReferenceFact]
    public async Task The_reference_restarts_and_so_do_we()
    {
        var (ours, theirs) = await Paired(referenceInvites: false);
        await using var _ = ours; await using var __ = theirs;
        await theirs.Kill();
        await ours.Sees(0);
        var missed = Clip.OfText("пока тебя не было");
        await ours.Node.CopyAsync(missed);
        await theirs.Restart();
        await ours.Sees(1);
        await ours.Wait<Event.Delivered>("the confirmation", e => e.Id == missed.Header.Id);
        // By its id: a clip that it had to ask for would have a new one. The event itself may have come before we could listen.
        Assert.Equal(missed.Header.Id, (string)(await theirs.Ask(new() { ["do"] = "paste" }, "clip"))["id"]!);
        await ours.Stop();
        await theirs.Sees(0);
        await theirs.Copy("а теперь тебя");
        await ours.Restart("Windows");
        await ours.Gets("а теперь тебя");
    }

    [ReferenceFact]
    public async Task Three_devices_and_the_reference_brings_the_third()
    {
        var (ours, theirs) = await Paired(referenceInvites: true);
        await using var _ = ours; await using var __ = theirs;
        await using var third = await Ours("Third");
        await theirs.Pair(third, invites: true);
        await ours.Wait<Event.Joined>("the news", e => e is { Name: "Third", By: "Linux" });
        await ours.Sees(2); await third.Sees(2); await theirs.Sees(2);
        Assert.Equal(2, await third.Copy("всем"));
        await ours.Gets("всем"); await theirs.Gets("всем");
        // One of ours goes, removed by the other: the reference passes it on and obeys.
        Assert.Null(await ours.Node.RemoveAsync([third.Node.Key]));
        await third.Wait<Event.Removed>("the news", e => e.By == "Windows");
        await theirs.Sees(1);
    }

    [ReferenceFact]
    public async Task The_reference_as_a_server_asks()
    {
        await using var ours = await Ours();
        await using var theirs = await Reference.Start("vps", headless: true);
        await theirs.Pair(ours, invites: false);
        await ours.Sees(1); await theirs.Sees(1);
        Assert.True((await ours.Node.StatusAsync()).Devices.Single().IsLimited);
        Assert.Equal(0, await ours.Copy("секрет"));
        var paste = theirs.Ask(new() { ["do"] = "paste" });
        ours.Node.Give((await ours.Wait<Event.Asked>("the question", e => e.Name == "vps")).Key, true);
        Assert.Equal("секрет", Encoding.UTF8.GetString(Convert.FromBase64String((string)(await paste)["data"]!)));
        await theirs.Copy("вывод");
        await ours.Wait<Event.Offered>("an offer", e => e.Clip.Text == "вывод" && e.From == "vps");
    }

    [ReferenceFact]
    public async Task We_as_a_server_ask()
    {
        await using var ours = await Ours("server", headless: true);
        await using var theirs = await Reference.Start("Linux");
        await theirs.Pair(ours, invites: true);
        await ours.Sees(1); await theirs.Sees(1);
        Assert.True((await ours.Node.StatusAsync()).IsLimited);
        Assert.Equal(0, (int)(await theirs.Copy("секрет"))["devices"]!);
        Assert.True(await ours.Node.AskAsync());
        await theirs.Ask(new() { ["do"] = "give", ["key"] = (string)(await theirs.Event("asked"))["key"]!, ["yes"] = true }, "ok");
        await ours.Gets("секрет");
    }

    [ReferenceFact]
    public async Task Copies_pass_through_the_reference()
    {
        // These two listen on localhost only and know nothing of each other but addresses that don't answer.
        await using var a = await TestDevice.Start("A");
        await using var b = await TestDevice.Start("B");
        await using var theirs = await Reference.Start("Linux");
        await theirs.Pair(a, invites: true);
        await theirs.Pair(b, invites: true);
        await theirs.Sees(2); await a.Sees(1); await b.Sees(1);
        Assert.Equal(1, await a.Copy("через Linux"));
        Assert.Equal("A", (await b.Gets("через Linux")).From);
        var image = TestDevice.Bytes(3_000_000, i => i * 13 >> 5);
        Assert.Equal(1, await b.Node.CopyAsync(Clip.OfImage("image/png", image)));
        Assert.True((await a.Wait<Event.Received>("image", e => e.Apply && e.Clip.IsImage)).Clip.Content.AsSpan().SequenceEqual(image));
    }
}
