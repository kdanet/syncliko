using System.Text;
using System.Text.Json;
using Syncliko.Client;

public class UpdatesTests
{
    public sealed class Memory : IUpdateMemory
    {
        public bool Automatic { get; set; } = true;
        public DateTimeOffset? Checked { get; set; }
        public string? Available { get; set; }
        public string? Told { get; set; }
    }

    public static Updates None => new(new Memory(), "0.6.0", "x.exe", _ => Task.FromResult("[]"u8.ToArray()));

    /// <summary>Ascending. The same list as in linux/crates/cli/src/updates.rs.</summary>
    [Fact]
    public void Order()
    {
        string[] all = ["0.6.0", "0.7.0-beta.1", "0.7.0-beta.2", "0.7.0-beta.10", "0.7.0", "0.7.1-beta.1", "0.7.1", "0.10.0", "1.0.0"];
        for (var i = 0; i < all.Length; i++) for (var j = 0; j < all.Length; j++) Assert.Equal(i > j, Updates.IsNewer(all[i], all[j]));
        foreach (var odd in new[] { "", "1", "1.0", "1.0.0.0", "v1.0.0", "1.0.0-rc.1", "1.0.0-beta", "1.0.0 ", "1.0.0\n", "1.0.0/../x", "٩.0.0", "9999999.0.0" }) Assert.False(Updates.IsNewer(odd, "0.1.0"), odd);
    }

    static string Release(string tag, string asset = "x.exe", bool draft = false, bool pre = false) =>
        $$"""{"tag_name":"{{tag}}","draft":{{(draft ? "true" : "false")}},"prerelease":{{(pre ? "true" : "false")}},"assets":[{"name":"SHA256SUMS"},{"name":"{{asset}}"}]}""";

    static string? Newest(string version, params string[] releases) => Updates.Newest(Encoding.UTF8.GetBytes($"[{string.Join(',', releases)}]"), version, "x.exe");

    [Fact]
    public void WhatCounts()
    {
        Assert.Equal("0.8.0", Newest("0.7.0", Release("v0.7.1"), Release("v0.8.0"), Release("v0.7.0")));
        Assert.Null(Newest("0.8.0", Release("v0.8.0"), Release("v0.7.0")));
        Assert.Null(Newest("0.7.0", Release("v0.8.0", "Syncliko.dmg"))); // for the Mac only
        Assert.Null(Newest("0.7.0", Release("v0.8.0", draft: true), Release("v0.8.1-beta.1", pre: true), Release("v0.8.2-beta.1"), Release("v0.8.3", pre: true), Release("nightly"), "{}", """{"tag_name":7}"""));
        // Whoever has a beta gets the next one, and the final version
        Assert.Equal("0.7.0-beta.2", Newest("0.7.0-beta.1", Release("v0.7.0-beta.2", pre: true), Release("v0.6.1")));
        Assert.Equal("0.7.0", Newest("0.7.0-beta.1", Release("v0.7.0-beta.2", pre: true), Release("v0.7.0")));
        Assert.ThrowsAny<JsonException>(() => Updates.Newest("{\"message\":\"rate limit\"}"u8.ToArray(), "0.7.0", "x.exe"));
    }

    [Fact]
    public async Task OnceADay()
    {
        var works = false;
        var m = new Memory();
        var u = new Updates(m, "0.7.0", "x.exe", _ => works ? Task.FromResult(Encoding.UTF8.GetBytes($"[{Release("v0.8.0")}]")) : throw new HttpRequestException());
        var now = DateTimeOffset.UtcNow;
        Assert.True(u.IsDue(now));
        Assert.False(await u.Check());
        Assert.Null(m.Checked);
        Assert.False(u.IsDue(now.AddHours(1)));
        Assert.True(u.IsDue(now.AddHours(5)));
        works = true;
        Assert.True(await u.Check());
        Assert.False(u.IsDue(now.AddHours(23)));
        Assert.True(u.IsDue(now.AddHours(25)));
        Assert.True(u.IsDue(now.AddDays(-30))); // the clock was wrong then
        m.Automatic = false;
        Assert.False(u.IsDue(now.AddHours(25)));
        // Installed meanwhile
        Assert.Equal("0.8.0", u.Available);
        Assert.Null(new Updates(m, "0.8.0", "x.exe", _ => throw new HttpRequestException()).Available);
    }
}
