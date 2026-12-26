using System.Text;
using Xunit;
using static Syncliko.Network.Tests.VectorTests;

namespace Syncliko.Network.Tests;

/// <summary>Everything that needs no connection.</summary>
public class ProtocolTests
{
    static SortedSet<Key> Keys(params IIdentity[] all) => [.. all.Select(i => i.Key)];

    [Fact]
    public void A_network_made_with_the_api()
    {
        var (mac, phone, pc, x, y) = (FileIdentity.Temporary(), FileIdentity.Temporary(), FileIdentity.Temporary(), FileIdentity.Temporary(), FileIdentity.Temporary());
        var onMac = DeviceNetwork.Start(mac, "Mac \"mini\"", "macos");
        onMac.Add(mac, phone.Spki, Role.Full, "Pixel", "android");
        static DeviceNetwork Copy(DeviceNetwork n) { var c = DeviceNetwork.Unknown(n.Id); c.Take(n.Statements); return c; }
        var onPhone = Copy(onMac);
        onPhone.Add(phone, pc.Spki, Role.Full, "PC", "linux");
        var onPc = Copy(onPhone);
        // The PC shows the Mac, which has never heard of it, why it belongs.
        onMac.Take(onPc.Proof(pc.Key, mac.Key));
        Assert.Equal(Role.Full, onMac.View.RoleOf(pc.Key));
        // The phone is stolen and adds a laptop, which adds another one and is hidden by a removal.
        onPhone.Add(phone, x.Spki, Role.Full, "X", "?");
        var onX = Copy(onPhone);
        var hidden = onX.Add(x, y.Spki, Role.Full, "Y", "?");
        onPc.Take(onPhone.Statements);
        var removal = onPc.Remove(pc, Keys(phone, x));
        onPc.Take(onX.Statements.Where(s => s.Id == hidden));
        Assert.Equal(["Mac 'mini'", "PC"], Members(onPc).Keys);
        Assert.Equal(pc.Key, onPc.View.RemovedBy(phone.Key));
        // Told to the phone, it knows that it's out, and by whom.
        Assert.Contains(onPc.Proof(pc.Key, phone.Key), s => s.Id == removal);
        Assert.Equal(Role.Full, onPhone.View.RoleOf(phone.Key));
        onPhone.Take(onPc.Proof(pc.Key, phone.Key));
        Assert.Null(onPhone.View.RoleOf(phone.Key));
        Assert.Throws<RefusedException>(() => onPhone.Add(phone, y.Spki, Role.Full, "Y", "?"));
        // A changed byte isn't signed.
        var s = onPc.Statements.First(s => s.Id == removal);
        var bytes = s.Bytes.ToArray();
        bytes[^5] ^= 1;
        Assert.Empty(onMac.Take([Statement.Parse(bytes, s.Signature)!]));
    }

    [Fact]
    public void A_limited_device_changes_nothing_but_can_leave()
    {
        var (mac, vps, other) = (FileIdentity.Temporary(), FileIdentity.Temporary(), FileIdentity.Temporary());
        var net = DeviceNetwork.Start(mac, "Mac", "macos");
        net.Add(mac, vps.Spki, Role.Limited, "vps", "linux");
        Assert.Throws<RefusedException>(() => net.Add(vps, other.Spki, Role.Full, "X", ""));
        Assert.Throws<RefusedException>(() => net.Remove(vps, Keys(mac)));
        net.Remove(vps, Keys(vps));
        Assert.Equal(["Mac"], Members(net).Keys);
    }

    [Fact]
    public void Orphans_are_asked_about_once_and_can_come_back()
    {
        var (mac, phone, pc) = (FileIdentity.Temporary(), FileIdentity.Temporary(), FileIdentity.Temporary());
        var net = DeviceNetwork.Start(mac, "Mac", "macos");
        net.Add(mac, phone.Spki, Role.Full, "Pixel", "android");
        net.Remove(mac, Keys(phone));
        // Signed by the phone while it hadn't heard of its removal.
        var onPhone = DeviceNetwork.Unknown(net.Id);
        onPhone.Take(net.Statements.Where(s => s.Kind != StatementKind.Remove));
        onPhone.Add(phone, pc.Spki, Role.Full, "PC", "windows");
        onPhone.Add(phone, pc.Spki, Role.Full, "PC again", "windows");
        net.Take(onPhone.Statements);
        var orphan = Assert.Single(net.View.Orphans());
        Assert.Equal((pc.Key, phone.Key), (orphan.Key, orphan.AddedBy));
        net.Add(mac, net.View.SpkiOf(pc.Key)!, orphan.Role, orphan.Name, orphan.Os);
        Assert.Empty(net.View.Orphans());
        Assert.Equal(Role.Full, net.View.RoleOf(pc.Key));
    }

    [Fact]
    public void A_network_takes_only_so_much()
    {
        var (mac, pc) = (FileIdentity.Temporary(), FileIdentity.Temporary());
        var net = DeviceNetwork.Start(mac, "Mac", "macos");
        net.Add(mac, pc.Spki, Role.Full, "PC", "windows");
        var spki = FileIdentity.Temporary().Spki;
        for (var i = 1; i < DeviceNetwork.MaxAdds; i++) net.Add(mac, spki, Role.Full, "X", "");
        Assert.True(Assert.Throws<RefusedException>(() => net.Add(mac, spki, Role.Full, "X", "")).IsFull);
        // Whoever is in can still be removed, and the others take it.
        var other = DeviceNetwork.Unknown(net.Id);
        other.Take(net.Statements);
        net.Remove(pc, new SortedSet<Key> { Key.OfSpki(spki) });
        Assert.Equal(["Mac", "PC"], Members(net).Keys.Order());
        Assert.Single(other.Take(net.Statements));
        Assert.Equal(net.Digest, other.Digest);
        // And stays out after a restart.
        var folder = TestDevice.NewFolder();
        var store = new Store(folder, pc.Key);
        store.Networks.Add(net);
        store.Save();
        Assert.Equal(["Mac", "PC"], Members(new Store(folder, pc.Key).Networks.Single()).Keys.Order());
        Directory.Delete(folder, recursive: true);
    }

    [Fact]
    public void Statements_are_read_in_one_way_only()
    {
        var me = FileIdentity.Temporary();
        var good = Statement.Start(me, "Мой \"ПК\"\\\u0007", "windows");
        Assert.Equal("Мой 'ПК'/", good.Name);
        var text = Encoding.UTF8.GetString(good.Bytes);
        Statement? Read(string t) => Statement.Parse(Encoding.UTF8.GetBytes(t), good.Signature);
        Assert.NotNull(Read(text));
        Assert.True(Read(text)!.IsSignedBy(me.Spki));
        Assert.Null(Read(text + "x"));
        Assert.Null(Read(text + "[]"));
        Assert.Null(Read(text[..^1]));
        Assert.Null(Read(text.Replace("windows", "\\u0077indows")));
        Assert.Null(Read("[\"start\",1,\"a\",\"b\",\"c\"]"));
        Assert.Null(Read("[[\"start\"]]"));
        Assert.Null(Read("[]"));
        Assert.Null(Read("{}"));
        Assert.Null(Statement.Parse([.. "[\""u8, 0xff, .. "\"]"u8], []));
        // Padding and stray bits would give one key several spellings.
        var key = good.By.ToString();
        Assert.NotNull(Key.Parse(key));
        Assert.Null(Key.Parse(key + "="));
        Assert.Null(Key.Parse(" " + key));
        Assert.Null(Key.Parse(key[..^1] + (char)(key[^1] + 1)));
        // Kept, though nobody here knows what it means.
        var later = $"[\"rename\",\"{good.Net}\",\"{key}\",\"{good.Net}\",\"x\"]";
        Assert.Equal(StatementKind.Unknown, Read(later)!.Kind);
        var net = DeviceNetwork.Start(me, "Mac", "");
        var bytes = Encoding.UTF8.GetBytes($"[\"rename\",\"{net.Id}\",\"{key}\",\"{net.Id}\",\"x\"]");
        Assert.Single(net.Take([Statement.Parse(bytes, me.Sign([.. "syncliko-net-2\0"u8, .. bytes]))!]));
        Assert.Equal(["Mac"], Members(net).Keys);
    }

    [Fact]
    public void Signatures_are_strict()
    {
        var me = FileIdentity.Temporary();
        byte[] message = [1, 2, 3];
        var signature = me.Sign(message);
        Assert.True(Crypto.Verify(me.Spki, message, signature));
        Assert.False(Crypto.Verify(me.Spki, [1, 2], signature));
        Assert.False(Crypto.Verify(FileIdentity.Temporary().Spki, message, signature));
        Assert.False(Crypto.Verify(me.Spki, message, [.. signature, 0]));
        Assert.False(Crypto.Verify(me.Spki, message, []));
        Assert.False(Crypto.Verify(me.Spki, message, [0x30, 0x81, signature[1], .. signature[2..]])); // a longer way to write the length
        var off = me.Spki.ToArray();
        off[^1] ^= 1; // not on the curve
        Assert.False(Crypto.Verify(off, message, signature));
        Assert.Equal(me.Spki, Crypto.SpkiOf(me.Certificate.RawData));
    }

    [Fact]
    public void The_order_of_clips()
    {
        const long hour = 3_600_000;
        var (mac, phone, pc) = (new ClipOrder(), new ClipOrder(), new ClipOrder());
        pc.Copied("X", "pc", 5 * hour, 1_000); // its clock is five hours ahead
        var y = phone.Copied("Y", "phone", 60_000, 60_000);
        Assert.True(mac.Received(y, "phone", "Y", 0, 60_000));
        var (a, b) = (phone.Now(61_000), pc.Now(61_000));
        Assert.True(phone.Learn(pc.Highest) && pc.Learn(phone.Highest));
        var raised = phone.Settle(b, 61_000);
        Assert.NotNull(raised); // the younger copy moves up
        Assert.Null(pc.Settle(a, 61_000));
        Assert.True(pc.Received(raised.Value, "phone", "Y", 1_000, 61_000));
        mac.Learn(phone.Highest); // told at once
        var w = mac.Copied("W", "mac", 70_000, 70_000);
        Assert.True(phone.Received(w, "mac", "W", 0, 70_000) && pc.Received(w, "mac", "W", 0, 70_000));
        Assert.False(mac.Received(y, "phone", "Y", 0, 70_000)); // late: only to Recent
        Assert.False(mac.Learn(ulong.MaxValue));
        // An absurd age is old, not young.
        Assert.True(mac.Received(w + 1, "pc", "Z", ulong.MaxValue, 80_000));
        Assert.Equal(80_000UL, mac.Now(80_000)!.Age);
    }

    [Fact]
    public void Messages_there_and_back()
    {
        var hello = new Hello { DeviceName = "ПК", Highest = 1UL << 52, Current = new Current { Age = 1, Id = "a", Origin = "b", Stamp = 2 }, Features = ["files"], ProtocolVersion = 2 };
        var back = Assert.IsType<Hello>(Message.Decode(hello.Encode()));
        Assert.Equal(("ПК", 1UL << 52, "b"), (back.DeviceName, back.Highest, back.Current!.Origin));
        var clip = Clip.OfText("привет\r\nмир");
        var m = Assert.IsType<ClipMessage>(Message.Decode(new ClipMessage(clip.Header) { Payload = clip.Content }.Encode()));
        Assert.Equal("привет\nмир", new Clip(m.Header, m.Payload.ToArray()).Text);
        Assert.Equal("{\"peers\":[]}", Encoding.UTF8.GetString(new Peers().Encode().Header));
        Assert.Equal("{\"id\":\"x\",\"offset\":3}", Encoding.UTF8.GetString(new Want { Id = "x", Offset = 3 }.Encode().Header));
        Assert.Equal(((int, int)?)(3, 4), Frame.Lengths(new Frame(1, [1, 2, 3], new byte[4]).Encode()));
        Assert.Null(Frame.Lengths([1, 0, 1, 0, 1, 0, 0, 0, 0]));
    }

    [Theory]
    [InlineData(0x10, "{}")]
    [InlineData(0x01, "{\"deviceName\":null}")]
    [InlineData(0x01, "{\"features\":[null]}")]
    [InlineData(0x01, "{\"highest\":-1}")]
    [InlineData(0x01, "{\"highest\":1.5}")]
    [InlineData(0x01, "{\"run\":\"a\",\"run\":\"b\"}")]
    [InlineData(0x01, "null")]
    [InlineData(0x01, "[]")]
    [InlineData(0x01, "")]
    [InlineData(0x01, "{} x")]
    [InlineData(0x50, "{\"nets\":[null]}")]
    [InlineData(0x50, "{\"nets\":null}")]
    [InlineData(0x53, "{\"peers\":[null]}")]
    [InlineData(0x53, "{\"peers\":[{\"endpoints\":[null]}]}")]
    [InlineData(0x53, "{\"peers\":[{\"endpoints\":[{\"port\":70000}]}]}")]
    [InlineData(0x10, "{\"age\":0,\"createdAt\":0,\"id\":\"\",\"kind\":\"\",\"mime\":\"\",\"net\":\"\",\"origin\":\"\",\"sensitive\":false,\"sha256\":\"\",\"size\":0,\"stamp\":0,\"only\":[null]}")]
    public void Nonsense_is_refused(int type, string header) =>
        Assert.Equal("badFrame", Assert.Throws<BadFrameException>(() => Message.Decode(new Frame((byte)type, Encoding.UTF8.GetBytes(header), default))).Code);

    [Fact]
    public void What_is_new_is_ignored()
    {
        Assert.Equal("unknownType", Assert.Throws<BadFrameException>(() => Message.Decode(new Frame(0x77, "{}"u8.ToArray(), default))).Code);
        Assert.Equal("a", Assert.IsType<Hello>(Message.Decode(new Frame(1, "{\"run\":\"a\",\"later\":{\"x\":[1]}}"u8.ToArray(), default))).Run);
    }

    [Fact]
    public void Names_from_elsewhere()
    {
        Assert.Equal("_.._etc_passwd", Files.SafeName("../../etc/passwd"));
        Assert.Equal("_.._Windows_x", Files.SafeName(@"..\..\Windows\x"));
        Assert.Equal("bashrc", Files.SafeName(".bashrc"));
        Assert.Equal("a_[31m_b_.txt", Files.SafeName("a\u001b[31m:b?.txt"));
        Assert.Equal("_CON.txt", Files.SafeName("CON.txt"));
        Assert.Equal("_con .txt", Files.SafeName("con .txt"));
        Assert.Equal("_COM1", Files.SafeName("COM1"));
        Assert.Equal("_lpt¹.a.b", Files.SafeName("lpt¹.a.b"));
        Assert.Equal("COMA", Files.SafeName("COMA"));
        Assert.Equal("a", Files.SafeName("a. ."));
        Assert.Equal("file", Files.SafeName("  "));
        var name = Files.SafeName(new string('ж', 300) + ".pdf");
        Assert.True(Encoding.UTF8.GetByteCount(name) <= 200 && name.EndsWith("ж.pdf", StringComparison.Ordinal));
    }

    [Fact]
    public void A_clock_that_moves()
    {
        var before = Clock.Running();
        Thread.Sleep(50);
        Assert.InRange(Clock.Running() - before, 30, 5_000);
        Assert.Equal(0, Clock.Before(before, ulong.MaxValue));
        Assert.Equal(before - 5, Clock.Before(before, 5));
    }

    [Fact]
    public void Which_addresses_are_overlays()
    {
        foreach (var (ip, overlay) in new[] { ("100.64.0.1", true), ("::ffff:100.127.1.1", true), ("100.128.0.1", false), ("192.168.1.1", false), ("fd7a:115c::1", true), ("2001:db8::1", false) })
            Assert.Equal(overlay, Addresses.IsOverlay(System.Net.IPAddress.Parse(ip)));
        Assert.Equal("192.168.1.1", Addresses.At(System.Net.IPAddress.Parse("::ffff:192.168.1.1"), 1).Host);
        Assert.True(Addresses.IsLinkLocal(System.Net.IPAddress.Parse("fe80::1")) && Addresses.IsLinkLocal(System.Net.IPAddress.Parse("169.254.3.4")));
    }
}
