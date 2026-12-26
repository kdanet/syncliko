using System.Text;
using System.Text.Json;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>protocol/network-vectors.json: every field of every vector.</summary>
public class VectorTests
{
    static readonly JsonElement All = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "network-vectors.json"))).RootElement;

    static string S(JsonElement e, string name) => e.GetProperty(name).GetString()!;
    static Hash H(JsonElement e, string name) => Hash.Parse(S(e, name))!.Value;

    internal static SortedDictionary<string, string> Members(DeviceNetwork n)
    {
        var all = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (var m in n.View.Members.Values) all[m.Name] = m.Role == Role.Full ? "full" : "limited";
        return all;
    }

    public static TheoryData<string> Networks() => [.. All.GetProperty("networks").EnumerateArray().Select(n => S(n, "name"))];

    [Theory, MemberData(nameof(Networks))]
    public void Members_follow_from_the_statements(string name)
    {
        var v = All.GetProperty("networks").EnumerateArray().Single(n => S(n, "name") == name);
        var given = v.GetProperty("statements").EnumerateArray().Select(s =>
        {
            var one = Statement.Parse(Crypto.Unb64(S(s, "payload"))!, Crypto.Unb64(S(s, "signature"))!)!;
            Assert.Equal(S(s, "id"), one.Id.ToString());
            return one;
        }).ToList();
        var want = v.GetProperty("members").EnumerateObject().ToDictionary(m => m.Name, m => m.Value.GetString()!);
        var kept = v.GetProperty("statements").EnumerateArray().Where(s => s.GetProperty("kept").GetBoolean()).Select(s => S(s, "id")).Order().ToList();
        foreach (var order in new[] { given, given.AsEnumerable().Reverse().ToList(), given.OrderBy(s => s.Id).ToList() })
        {
            var net = DeviceNetwork.Unknown(H(v, "network"));
            net.Take(order);
            Assert.Equal(want, Members(net));
            Assert.Equal(S(v, "digest"), net.Digest.ToString());
            Assert.Equal(kept, net.Statements.Select(s => s.Id.ToString()).Order());
        }
        // One by one, in the worst order, until nothing is left to bring.
        var slow = DeviceNetwork.Unknown(H(v, "network"));
        for (var i = 0; i < given.Count; i++) foreach (var s in given.AsEnumerable().Reverse()) slow.Take([s]);
        Assert.Equal(want, Members(slow));
    }

    [Fact]
    public void Pairing_codes()
    {
        var count = 0;
        foreach (var p in All.GetProperty("pairing").EnumerateArray())
        {
            var how = (How)p.GetProperty("how").GetInt32();
            var (j, i) = (new Key(H(p, "joiner")), new Key(H(p, "inviter")));
            Assert.Equal(S(p, "commit"), PairingCode.Commit(j, i, H(p, "joinerNonce")).ToString());
            var t = PairingCode.Transcript(how, j, i, Encoding.UTF8.GetBytes(S(p, "startHeader")), Encoding.UTF8.GetBytes(S(p, "answerHeader")), H(p, "joinerNonce"), H(p, "inviterNonce"));
            Assert.Equal(S(p, "transcript"), t.ToString());
            Assert.Equal(S(p, "digits"), PairingCode.Digits(t));
            var token = Crypto.Unb64(S(p, "token"))!;
            Assert.Equal(S(p, "joinerProof"), PairingCode.JoinerProof(token, t).ToString());
            Assert.Equal(S(p, "inviterProof"), PairingCode.InviterProof(token, t).ToString());
            count++;
        }
        Assert.Equal(2, count);
    }

    [Fact]
    public void Invites()
    {
        foreach (var v in All.GetProperty("invites").EnumerateArray())
        {
            var i = Invite.Parse(S(v, "url"))!;
            Assert.Equal((S(v, "key"), S(v, "token"), v.GetProperty("port").GetInt32()), (i.Key.ToString(), Crypto.B64(i.Token), i.Port));
            Assert.Equal(v.GetProperty("hosts").EnumerateArray().Select(h => h.GetString()), i.Hosts);
            Assert.Equal(S(v, "url"), i.Url);
            // Whatever is cut off or changed is refused, never read as something else.
            for (var n = 0; n < i.Url.Length; n++) if (Invite.Parse(i.Url[..n]) is { } cut) Assert.True(cut.Hosts.Count < i.Hosts.Count);
        }
        foreach (var bad in new[] { "", "syncliko://pair/", "syncliko://pair/AAAA", "syncliko://pair/1", "https://a.example" }) Assert.Null(Invite.Parse(bad));
    }

    [Fact]
    public void Links()
    {
        foreach (var l in All.GetProperty("links").EnumerateArray()) Assert.Equal(l.GetProperty("isLink").GetBoolean(), ClipRules.IsLink(S(l, "text")));
    }

    [Fact]
    public void Nothing_in_the_vectors_is_left_out() =>
        Assert.Equal(["invites", "links", "networks", "pairing", "protocolVersion"], All.EnumerateObject().Select(p => p.Name).Order(StringComparer.Ordinal));
}
