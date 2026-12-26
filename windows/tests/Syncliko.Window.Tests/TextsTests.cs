using System.Reflection;
using Syncliko.Client;

public class TextsTests
{
    static Dictionary<string, string> All(bool russian)
    {
        Texts.Russian = russian;
        var all = typeof(Texts).GetProperties(BindingFlags.Public | BindingFlags.Static).Where(p => p.PropertyType == typeof(string)).ToDictionary(p => p.Name, p => (string)p.GetValue(null)!);
        foreach (var m in typeof(Texts).GetMethods(BindingFlags.Public | BindingFlags.Static).Where(m => m.ReturnType == typeof(string) && !m.IsSpecialName && m.GetParameters() is [{ ParameterType: var t }] && t == typeof(string))) all[m.Name] = (string)m.Invoke(null, ["NAME"])!;
        return all;
    }

    [Fact]
    public void BothLanguagesAreComplete()
    {
        var (en, ru) = (All(false), All(true));
        Texts.Russian = false;
        Assert.True(en.Count > 80);
        foreach (var (name, e) in en)
        {
            var r = ru[name];
            Assert.False(string.IsNullOrWhiteSpace(e) || string.IsNullOrWhiteSpace(r), name);
            Assert.DoesNotContain(e, c => c is >= 'а' and <= 'я');
            if (name is nameof(Texts.AppName) or nameof(Texts.Say) or nameof(Texts.Why)) continue;
            Assert.Contains(r, c => c is >= 'а' and <= 'я' or >= 'А' and <= 'Я');
            Assert.Equal(e[^1] is '…' or '?', r[^1] is '…' or '?');
            Assert.Equal(e.Contains("NAME"), r.Contains("NAME"));
        }
    }

    [Fact]
    public void Numbers()
    {
        const long M = 60_000, Now = 10_000_000_000;
        Texts.Russian = true;
        Assert.Equal(["1 устройство", "3 устройства", "5 устройств", "11 устройств", "12 устройств", "21 устройство", "104 устройства", "112 устройств"], new long[] { 1, 3, 5, 11, 12, 21, 104, 112 }.Select(Texts.Devices));
        Assert.Equal("1,5 МБ", Texts.Size(1536 * 1024));
        Assert.Equal("Код устарел или уже использован.", Texts.Say("the code has expired or was used already"));
        Assert.Equal("Can't save: disk full", Texts.Say("can't save: disk full"));
        Texts.Russian = false;
        Assert.Equal(["1 device", "2 devices"], new long[] { 1, 2 }.Select(Texts.Devices));
        Assert.Equal(["0 B", "1023 B", "1 KB", "1.5 KB", "200 MB"], new long[] { 0, 1023, 1024, 1536, 200 * 1024 * 1024 }.Select(Texts.Size));
        Assert.Equal(["not connected yet", "here just now", "here just now", "here 59 min ago", "here 1 h ago", "here 23 h ago", "here 1 day ago", "here 2 days ago"],
            new[] { 0, Now + M, Now - 1, Now - 59 * M, Now - 60 * M, Now - 1439 * M, Now - 1440 * M, Now - 2880 * M }.Select(s => Texts.Ago(s, Now)));
    }

    /// <summary>What the agent says while pairing, removing and sending, all from linux/crates/net and protocol.</summary>
    [Theory]
    [InlineData("this isn't a Syncliko invite")]
    [InlineData("the other device can't be reached")]
    [InlineData("the code has expired or was used already")]
    [InlineData("the other device is pairing with somebody else")]
    [InlineData("declined on the other device")]
    [InlineData("both devices already belong to different networks; let one of them leave its network first")]
    [InlineData("the check failed: somebody may be interfering. Start again with a new code")]
    [InlineData("the connection was lost")]
    [InlineData("this device may not add others")]
    [InlineData("this device may not change the network")]
    [InlineData("the network has too many changes; start a new one")]
    [InlineData("the device is still in; start a new network")]
    [InlineData("no such device")]
    [InlineData("no such file")]
    [InlineData("stopped")]
    [InlineData("nothing copied yet")]
    [InlineData("nothing copied in this network")]
    [InlineData("nothing to give")]
    [InlineData("paused")]
    [InlineData("declined")]
    [InlineData("cancelled")]
    [InlineData("failed")]
    [InlineData("noSpace")]
    [InlineData("another user's program answers instead of Syncliko")]
    [InlineData("interrupted")]
    [InlineData("the file changed")]
    [InlineData("the file arrived damaged")]
    [InlineData("the device was removed")]
    [InlineData("The clocks of this device and Mac. Mini are 12 min apart. After a break an older copy may win.")]
    [InlineData("Two machines use the key of Pixel 11. Remove it and pair both again.")]
    public void TheAgentIsTranslated(string message)
    {
        Texts.Russian = true;
        try
        {
            Assert.DoesNotContain(message, Texts.Say(message));
            Assert.Contains(Texts.Say(message), c => c is >= 'а' and <= 'я');
            if (message.StartsWith("The clocks")) Assert.Contains("Mac. Mini расходятся на 12 мин", Texts.Say(message));
        }
        finally { Texts.Russian = false; }
        Assert.DoesNotContain(Texts.Say(message), c => c is >= 'а' and <= 'я');
    }
}
