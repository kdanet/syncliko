using Syncliko.Client;

public class ApiTests
{
    [Fact]
    public void RequestsAreTheLinesOfApiRs()
    {
        Assert.Equal("""{"do":"status"}""", Request.Status().ToJson());
        Assert.Equal("""{"do":"pair","nearby":true}""", Request.Pair(nearby: true).ToJson());
        Assert.Equal("""{"do":"join","invite":"syncliko://pair/ABC"}""", Request.JoinInvite("syncliko://pair/ABC").ToJson());
        Assert.Equal("""{"do":"join","key":"k"}""", Request.JoinNearby("k").ToJson());
        Assert.Equal("""{"do":"answer","yes":false}""", Request.Answer(false).ToJson());
        Assert.Equal("""{"do":"remove","keys":["a","b"]}""", Request.Remove(["a", "b"]).ToJson());
        Assert.Equal("""{"do":"adopt","keys":["a"]}""", Request.Adopt("a").ToJson());
        Assert.Equal("""{"do":"startOver"}""", Request.StartOver().ToJson());
        Assert.Equal("""{"do":"switch","key":"a","on":false}""", Request.Switch("a", false).ToJson());
        Assert.Equal("""{"do":"pause","on":true}""", Request.Pause(true).ToJson());
        Assert.Equal("""{"do":"allowFile","id":"1"}""", Request.AllowFile("1").ToJson());
        Assert.Equal("""{"do":"cancelFile","id":"1"}""", Request.CancelFile("1").ToJson());
        Assert.Equal("{\"do\":\"send\",\"path\":\"C:\\\\a b\\\\\\u0444.txt\",\"to\":\"k\"}", Request.Send(@"C:\a b\ф.txt", "k").ToJson());
        Assert.DoesNotContain('\n', Request.JoinInvite("a\nb").ToJson());
    }

    [Fact]
    public void Status()
    {
        var s = Assert.IsType<Status>(Answer.Parse("""{"is":"status","key":"me","name":"PC","port":47833,"paused":true,"limited":false,"networks":["n"],"devices":[{"key":"k","name":"Pixel","os":"android","state":"connected","limited":false,"addedBy":"Mac","seen":1766570000000,"on":true,"informed":false,"networks":["n"]}],"orphans":[{"key":"o","name":"X","os":"linux","state":"away","limited":true,"seen":0,"on":true,"informed":true,"networks":[]}]}"""));
        Assert.True(s.Paused);
        Assert.Equal(new DeviceInfo { Key = "k", Name = "Pixel", Os = "android", State = "connected", AddedBy = "Mac", Seen = 1766570000000, Informed = false }, s.Devices.Single());
        Assert.Null(s.Orphans.Single().AddedBy);
    }

    [Fact]
    public void TheOthers()
    {
        Assert.IsType<Fine>(Answer.Parse("""{"is":"ok"}"""));
        Assert.Equal(new Failed("no", "refused"), Answer.Parse("""{"is":"error","message":"no","code":"refused"}"""));
        Assert.Equal(new Failed("no"), Answer.Parse("""{"message":"no","is":"error"}"""));
        Assert.Equal(new Invited(""), Answer.Parse("""{"is":"invite","url":""}"""));
        Assert.Equal(new Compare("482 913", "Pixel", 3, true, false), Answer.Parse("""{"is":"compare","digits":"482 913","name":"Pixel","os":"android","devices":3,"adds":true,"limited":false}"""));
        Assert.Equal(new Paired("Pixel"), Answer.Parse("""{"is":"done","name":"Pixel"}"""));
        Assert.Equal(["k", "Mac"], Assert.IsType<Nearby>(Answer.Parse("""{"is":"nearby","devices":[["k","Mac"]]}""")).Devices.Single());
        Assert.Equal(new Transfer("1", "a.txt", "moving") { Bytes = 5, Sending = true, Peer = "k", PeerName = "Mac" }, Answer.Parse("""{"is":"file","id":"1","peer":"k","peerName":"Mac","name":"a.txt","size":null,"bytes":5,"sending":true,"state":"moving","path":null,"error":null}"""));
        Assert.IsType<Copied>(Answer.Parse("""{"is":"clip","id":"1","kind":"text","mime":"text/plain","secret":false,"copiedAt":1,"from":"Mac","data":"YQ==","apply":true}"""));
        Assert.Equal(typeof(Answer), Answer.Parse("""{"is":"somethingNew","a":1}""")!.GetType());
        foreach (var bad in new[] { "", "{", "[]", "1", "{}", """{"is":1}""", """{"is":"error"}""" }) Assert.Null(Answer.Parse(bad));
    }
}
