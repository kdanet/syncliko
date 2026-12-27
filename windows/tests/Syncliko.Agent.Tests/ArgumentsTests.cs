using Xunit;

namespace Syncliko.Agent.Tests;

public class ArgumentsTests
{
    static Command Read(string line) => Arguments.Parse(line.Split(' ', StringSplitOptions.RemoveEmptyEntries)).Command;

    [Fact]
    public void Commands()
    {
        Assert.Equal(new Command.Pair(false, null), Read("pair"));
        Assert.Equal(new Command.Pair(true, false), Read("pair --full --nearby"));
        Assert.Equal(new Command.Pair(false, true), Read("pair --limited"));
        Assert.Equal(new Command.Join(true), Read("join --nearby"));
        Assert.Equal(new Command.Leave(true), Read("leave -y"));
        Assert.Equal(new Command.StartOver(false), Read("start-over"));
        Assert.Equal(new Command.Paste(true, true), Read("paste -n --reveal"));
        Assert.Equal(new Command.Allow("vps", true), Read("allow vps --no"));
        Assert.Equal(new Command.Run(true, 4000, "PC", true), Read("run --headless --port 4000 --name=PC --no-discovery"));
        Assert.Equal(new Command.Manage("stop"), Read("service stop"));
        Assert.Equal(new Command.Updates(null), Read("updates"));
        Assert.Equal(new Command.Updates(false), Read("updates --automatic off"));
        var r = Assert.IsType<Command.Remove>(Read("remove a b --yes"));
        Assert.Equal("a b True", $"{string.Join(' ', r.Device)} {r.Yes}");
        var c = Assert.IsType<Command.Copy>(Read("copy --to a --secret --to=b --type image/png"));
        Assert.Equal("a b True image/png", $"{string.Join(' ', c.To)} {c.Secret} {c.Type}");
        var s = Assert.IsType<Command.Send>(Read("send --to a -- -x y"));
        Assert.Equal("-x y a", $"{string.Join(' ', s.File)} {s.To}");
    }

    /// <summary>As Windows starts us for a click on a notification.</summary>
    [Fact]
    public void Started_by_Com() => Assert.Equal(new Command.Run(false, null, null, false), Read("run -Embedding"));

    [Fact]
    public void Json_stands_anywhere()
    {
        Assert.True(Arguments.Parse(["--json", "status"]).Json);
        Assert.True(Arguments.Parse(["devices", "--json"]).Json);
        Assert.False(Arguments.Parse(["status"]).Json);
    }

    [Theory]
    [InlineData("")] [InlineData("dance")] [InlineData("--dance")] [InlineData("status --dance")] [InlineData("status now")] [InlineData("pair --full --limited")] [InlineData("send a")]
    [InlineData("send --to a")] [InlineData("send a --to")] [InlineData("allow")] [InlineData("run --port 70000")] [InlineData("run --name a --name b")] [InlineData("service")] [InlineData("service dance")] [InlineData("updates --automatic maybe")]
    public void Mistakes(string line) => Assert.True(Assert.IsType<Command.Print>(Read(line)).IsError);

    [Theory]
    [InlineData("--help")] [InlineData("-h")] [InlineData("help")] [InlineData("copy --help")] [InlineData("--version")] [InlineData("-V")]
    public void Questions(string line) => Assert.False(Assert.IsType<Command.Print>(Read(line)).IsError);

    [Fact]
    public void Version() => Assert.Matches(@"^syncliko \d+\.\d+\.\d+(-beta\.\d+)?$", Assert.IsType<Command.Print>(Read("-V")).Text);
}
