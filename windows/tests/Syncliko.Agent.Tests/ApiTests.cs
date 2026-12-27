using System.Text;
using System.Text.Json;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>The lines have to be those of linux/crates/cli/src/api.rs.</summary>
public class ApiTests
{
    static string Line(Answer a) { var l = Encoding.UTF8.GetString(a.ToLine()); Assert.EndsWith("\n", l); Assert.Equal(1, l.Count(c => c == '\n')); return l.TrimEnd('\n'); }

    [Fact]
    public void Requests()
    {
        Assert.Equal(new Request.Status(), Request.Parse("""{"do":"status"}"""));
        Assert.Equal(new Request.Pair(true), Request.Parse("""{"do":"pair","nearby":true}"""));
        Assert.Equal(new Request.Pair(Limited: false), Request.Parse("""{"do":"pair","nearby":false,"limited":false}"""));
        Assert.Equal(new Request.Join("syncliko://pair/A"), Request.Parse("""{"do":"join","invite":"syncliko://pair/A","key":null,"limited":null}"""));
        Assert.Equal(new Request.Answer(true), Request.Parse("""{"yes":true,"do":"answer"}"""));
        Assert.Equal(new Request.FindNearby(), Request.Parse("""{"do":"nearby"}"""));
        Assert.Equal(["a", "b"], Assert.IsType<Request.Remove>(Request.Parse("""{"do":"remove","keys":["a","b"]}""")).Keys);
        Assert.Equal(new Request.StartOver(), Request.Parse("""{"do":"startOver"}"""));
        Assert.Equal(new Request.Switch("k", false), Request.Parse("""{"do":"switch","key":"k","on":false}"""));
        Assert.Equal(new Request.Send(@"C:\a\ф.txt", "k"), Request.Parse("""{"do":"send","path":"C:\\a\\ф.txt","to":"k","new":1}"""));
        Assert.Equal(new Request.AllowFile("1"), Request.Parse("""{"do":"allowFile","id":"1"}"""));
        var copy = Assert.IsType<Request.Copy>(Request.Parse("""{"do":"copy","data":"0L8="}"""));
        Assert.Equal(("п", null, false, null), (Encoding.UTF8.GetString(copy.Data), copy.Mime, copy.Secret, copy.To));
        Assert.Equal(new Request.Pick("a", true), Request.Parse("""{"do":"pick","id":"a","paste":true}"""));
        Assert.Equal(new Request.Recent("x"), Request.Parse("""{"do":"recent","search":"x"}"""));
        Assert.Equal(new Request.Keep(Hides: false), Request.Parse("""{"do":"keep","hides":false}"""));
        Assert.Null(Assert.IsType<Request.Forget>(Request.Parse("""{"do":"forget"}""")).Ids);
        Assert.Equal(["a"], Assert.IsType<Request.ForgetFiles>(Request.Parse("""{"do":"forgetFiles","ids":["a"]}""")).Ids!);
        Assert.Equal(new Request.FindFiles(), Request.Parse("""{"do":"files"}"""));
        Assert.Equal(new Request.Undo(), Request.Parse("""{"do":"undo"}"""));
        Assert.Equal(new Request.Pin("a", true), Request.Parse("""{"do":"pin","id":"a","on":true}"""));
        Assert.Equal(new Request.Give("k", true, 10), Request.Parse("""{"do":"give","key":"k","yes":true,"minutes":10}"""));
        foreach (var bad in new[] { "", "{", "null", "[]", "{}", """{"do":"dance"}""", """{"do":"switch","key":"k"}""", """{"do":"switch","key":null,"on":true}""", """{"do":"copy","data":"?"}""" })
            Assert.ThrowsAny<JsonException>(() => Request.Parse(bad));
    }

    [Fact]
    public void Answers()
    {
        Assert.Equal("""{"is":"ok"}""", Line(new Answer.Ok()));
        Assert.Equal("""{"is":"error","message":"no","code":"refused"}""", Line(new Answer.Failed("no", "refused")));
        Assert.Equal("""{"is":"nearby","devices":[["k","Mac “Danil”"]]}""", Line(new Answer.Nearby([["k", "Mac “Danil”"]])));
        Assert.Equal("""{"is":"clip","id":"1","kind":"text","mime":"text/plain","secret":false,"copiedAt":5,"from":"Mac","data":"+/+/","apply":true}""",
            Line(new Answer.Clip("1", "text", "text/plain", false, 5, "Mac", [0xfb, 0xff, 0xbf], true)));
        Assert.Equal("""{"is":"file","id":"1","peer":"k","peerName":"Mac","name":"a","size":null,"bytes":5,"sending":true,"state":"moving","path":null,"error":null,"at":7}""",
            Line(new Answer.File("1", "k", "Mac", "a", null, 5, true, "moving", null, null, 7)));
        Assert.Equal("""{"is":"files","files":[]}""", Line(new Answer.Files([])));
        Assert.Equal("""{"is":"recent","clips":[{"id":"a","kind":"text","mime":"text/plain","secret":false,"size":1,"at":2,"sent":true,"pinned":false,"preview":"x","file":"f"}],"limit":30,"hides":true,"shortcut":"Win+Alt+V","refused":false,"removed":0,"paused":false,"alone":false}""",
            Line(new Answer.Recent([new("a", "text", "text/plain", false, 1, 2, true, false, "x", "f")], 30, true, "Win+Alt+V", false, 0, false, false)));
        Assert.Equal("""{"is":"recentChanged"}""", Line(new Answer.RecentChanged()));
        var d = new DeviceInfo("k", "Pixel", "android", "connected", false, 7, true, true, ["n"]);
        Assert.Equal("""{"is":"status","key":"me","name":"PC","port":1,"paused":false,"limited":false,"networks":[],"devices":[{"key":"k","name":"Pixel","os":"android","state":"connected","limited":false,"seen":7,"on":true,"informed":true,"networks":["n"]}],"orphans":[]}""",
            Line(new Answer.Status("me", "PC", 1, false, false, [], [d], [])));
        Assert.Contains("\"addedBy\":\"Mac\"", Line(new Answer.Status("", "", 1, false, false, [], [d with { AddedBy = "Mac" }], [])));
    }

    [Fact]
    public void Everything_comes_back_as_it_was()
    {
        Answer[] all = [new Answer.Invite("syncliko://pair/A"), new Answer.Compare("123 456", "Mac", "macos", 3, true, false), new Answer.Done("Mac"), new Answer.Sent(2), new Answer.Transfer("1"),
            new Answer.Changed(), new Answer.Asked("k", "vps"), new Answer.Joined("a", "b"), new Answer.Removed("a"), new Answer.Delivered("1", "k"), new Answer.Notice("a\nb")];
        foreach (var a in all) Assert.Equal(a, Answer.Parse(Line(a)));
        foreach (var r in new Request[] { new Request.Pair(true, false), new Request.Join(Key: "k"), new Request.Leave(), new Request.Pause(true), new Request.Paste(true), new Request.Give("k", false), new Request.CancelFile("1"), new Request.Watch() })
            Assert.Equal(r, Request.Parse(Encoding.UTF8.GetString(r.ToLine())));
    }
}
