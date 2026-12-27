using System.Text;
using Syncliko.Network;
using Xunit;

namespace Syncliko.Agent.Tests;

public class BoardTests
{
    static readonly Format Html = new(0xc001, "HTML Format"), Png = new(0xc002, "PNG"), Jpeg = new(0xc003, "JFIF");
    static Format Named(string name) => new(0xc0ff, name);

    [Fact]
    public void Chooses_what_was_meant()
    {
        Assert.Equal(Format.Text, Board.Choose([Html, Format.Text, new(1), new(7)]));
        // Excel and Word: pictures of the text come first
        Assert.Equal(Format.Text, Board.Choose([new(14), Format.Bitmap, Html, Format.Text, Format.Dib, Format.DibV5]));
        // A browser's "copy image"
        Assert.Equal(Png, Board.Choose([Html, Png, Format.Dib, Format.DibV5, Format.Bitmap]));
        Assert.Equal(Png, Board.Choose([Png, Format.Text]));
        Assert.Equal(Format.Text, Board.Choose([Format.Text, Png]));
        Assert.Equal(Png, Board.Choose([Jpeg, Format.Dib, Png]));
        Assert.Equal(Jpeg, Board.Choose([Format.Dib, Jpeg]));
        // The bitmap that the program itself has written stands first
        Assert.Equal(Format.DibV5, Board.Choose([Format.DibV5, Format.Dib, Format.Bitmap]));
        Assert.Equal(Format.Dib, Board.Choose([Format.Dib, Format.DibV5, Format.Bitmap]));
        Assert.Equal(Format.Dib, Board.Choose([Format.Bitmap, Format.Dib, Format.DibV5]));
        // Files copied in Explorer
        Assert.Null(Board.Choose([Named("Shell IDList Array"), Format.Files, Named("FileNameW"), Format.Text]));
        Assert.Null(Board.Choose([Html]));
        Assert.Null(Board.Choose([]));
    }

    [Fact]
    public void Any_mark_makes_a_secret()
    {
        byte[] no = [0, 0, 0, 0], yes = [1, 0, 0, 0];
        bool Secret(string name, byte[]? content) => Board.IsSecret([Format.Text, Named(name)], f => f.Name == name ? content : null);
        Assert.True(Secret("ExcludeClipboardContentFromMonitorProcessing", null));
        Assert.True(Secret("Clipboard Viewer Ignore", []));
        Assert.True(Secret("CanIncludeInClipboardHistory", no));
        Assert.True(Secret("CanUploadToCloudClipboard", no));
        Assert.False(Secret("CanIncludeInClipboardHistory", yes));
        Assert.False(Secret("CanUploadToCloudClipboard", null));
        Assert.False(Secret("HTML Format", no));
    }

    static byte[] Utf16(string s) => Encoding.Unicode.GetBytes(s);

    [Fact]
    public void Text_travels_with_LF()
    {
        // Behind the zero is whatever was in memory before.
        var c = Board.Take(new Raw(Format.Text, Utf16("раз\r\nдва\n\0мусор"), true))!;
        Assert.Equal(("text", "text/plain;charset=utf-8", "раз\nдва\n", true), (c.Kind, c.Mime, Encoding.UTF8.GetString(c.Data), c.IsSecret));
        Assert.Equal("no zero", Encoding.UTF8.GetString(Board.Take(new Raw(Format.Text, Utf16("no zero"), false))!.Data));
        Assert.Null(Board.Take(new Raw(Format.Text, Utf16("\0abc"), false)));
        Assert.Null(Board.Take(new Raw(Format.Text, new byte[Protocol.MaxClip * 2 + 2].Select((_, i) => (byte)(i % 2 == 0 ? 65 : 0)).ToArray(), false)));
        Assert.Equal("a\r\nb\r\nc\0", Encoding.Unicode.GetString(Board.WindowsText("a\nb\r\nc")));
    }

    [Fact]
    public void Pictures_travel_as_files()
    {
        var p = PicturesTests.Sample(9, 5);
        var png = Pictures.ToPng(p);
        // A PNG as it is, but without what follows it in memory
        Assert.Equal(png, Board.Take(new Raw(Png, [.. png, 0, 0, 0], false))!.Data);
        Assert.Equal(png, Board.Take(new Raw(Png, png, false))!.Data);
        Assert.Equal(("image", "image/png"), Board.Take(new Raw(Format.DibV5, Pictures.ToDibV5(p), false)) is { } c ? (c.Kind, c.Mime) : default);
        Assert.Equal("image/jpeg", Board.Take(new Raw(Jpeg, [0xff, 0xd8, 0xff, 1], false))!.Mime);
        Assert.Null(Board.Take(new Raw(Png, [1, 2, 3, 4], false)));
        Assert.Null(Board.Take(new Raw(Format.Dib, [1, 2, 3, 4], false)));
    }

    static string Names(Put p) => string.Join(" ", p.Formats.Select(f => f.Format.Name.Length > 0 ? f.Format.Name : f.Format.Id.ToString()));

    [Fact]
    public void What_is_put_there()
    {
        var text = Board.ToPut(Clip.OfText("a\nb"), new SmallDecoder(), 5, out _)!;
        Assert.Equal(("13 Syncliko CanUploadToCloudClipboard", 5), (Names(text), text.Until));
        Assert.Equal("a\r\nb\0", Encoding.Unicode.GetString(text.Formats[0].Data));
        Assert.Equal(new byte[4], text.Formats[2].Data);
        // A secret with all the marks, and we would recognise it ourselves
        var secret = Board.ToPut(Clip.OfText("x", secret: true), new SmallDecoder(), 5, out _)!;
        Assert.Equal("13 Syncliko CanUploadToCloudClipboard ExcludeClipboardContentFromMonitorProcessing CanIncludeInClipboardHistory Clipboard Viewer Ignore", Names(secret));
        foreach (var i in new[] { 2, 3, 4, 5 }) Assert.True(Board.IsSecret([secret.Formats[i].Format], _ => secret.Formats[i].Data));

        var png = Pictures.ToPng(PicturesTests.Sample(4, 4));
        var picture = Board.ToPut(Clip.OfImage("image/png", png), new SmallDecoder(), 5, out _)!;
        Assert.Equal("PNG 17 Syncliko CanUploadToCloudClipboard", Names(picture));
        Assert.Equal(png, picture.Formats[0].Data);
        var photo = Board.ToPut(Clip.OfImage("image/jpeg", [0xff, 0xd8, 0xff, 1]), new SmallDecoder(), 5, out _)!;
        Assert.Equal("PNG 17 JFIF Syncliko CanUploadToCloudClipboard", Names(photo));
        Assert.Equal("image/png", Pictures.TypeOf(photo.Formats[0].Data));
        // Neither PNG nor JPEG, whatever it calls itself
        Assert.Null(Board.ToPut(Clip.OfImage("image/heic", [1, 2, 3]), new SmallDecoder(), 5, out _));
    }

    [Fact]
    public void Echoes_and_storms()
    {
        long now = 0;
        var e = new Echo(() => now);
        Copied Text(string s) => new("text", "", Encoding.UTF8.GetBytes(s), false);
        e.Received([("text", "one\ntwo\n"u8.ToArray())]);
        Assert.Equal(Verdict.Echo, e.Check(Text("one\r\ntwo")));
        Assert.Equal(Verdict.New, e.Check(Text("three")));
        now += 20_000;
        Assert.Equal(Verdict.New, e.Check(Text("three"))); // copied again by a person
        Assert.Single(Enumerable.Range(0, 6).Select(_ => e.Check(Text("three"))), Verdict.Storm);
        Assert.Equal(Verdict.Echo, e.Check(Text("four"))); // off for a minute
        now += 60_001;
        Assert.Equal(Verdict.New, e.Check(Text("four")));
    }

    /// <summary>The password, the name, the password once more: each is a new copy, however quick somebody is.</summary>
    [Fact]
    public void Only_what_is_there_now_can_be_an_echo()
    {
        var e = new Echo(() => 0);
        Copied Text(string s) => new("text", "", Encoding.UTF8.GetBytes(s), false);
        for (var i = 0; i < 10; i++) Assert.Equal((Verdict.New, Verdict.New), (e.Check(Text("password")), e.Check(Text("name"))));
        Assert.Equal(Verdict.Echo, e.Check(Text("name")));
        // Copied here, then something came from another device, then the first again
        e.Received([("text", "theirs"u8.ToArray())]);
        Assert.Equal(Verdict.Echo, e.Check(Text("theirs")));
        Assert.Equal(Verdict.New, e.Check(Text("name")));
        // Not clear yet whether it got there: both can come back
        e.Received([("text", "theirs"u8.ToArray())], isUnsure: true);
        Assert.Equal((Verdict.Echo, Verdict.Echo), (e.Check(Text("name")), e.Check(Text("theirs"))));
    }

    /// <summary>Another bridge knows bitmaps only: what comes back is no longer the file we had.</summary>
    [Fact]
    public void A_picture_is_recognised_as_a_bitmap()
    {
        var photo = Clip.OfImage("image/jpeg", [0xff, 0xd8, 0xff, 1]);
        var put = Board.ToPut(photo, new SmallDecoder(), 5, out var echoes)!;
        var e = new Echo(() => 0);
        e.Received(echoes);
        Assert.Equal(Verdict.Echo, e.Check(Board.Take(new Raw(Format.DibV5, put.Formats[1].Data, false))!));
        Assert.Equal(Verdict.New, e.Check(Board.Take(new Raw(Format.DibV5, Pictures.ToDibV5(PicturesTests.Sample(4, 4)), false))!));
    }

    [Fact]
    public async Task The_lock_screen()
    {
        long now = 0;
        var w = new Waiting(() => now) { IsLocked = true };
        var p = new Put([], 120_000);
        w.Add(p);
        Assert.Null(w.Due());
        w.IsLocked = false;
        Assert.Equal(p, w.Due());
        Assert.Equal(p, w.Due()); // until it is there
        w.Clear();
        Assert.Null(w.Due());
        // Somebody has just copied something: is it new?
        var after = new TaskCompletionSource<bool>();
        w.Add(p with { After = 1, Written = after });
        w.IsUnsure = true;
        Assert.Null(w.Due());
        w.Copied(1); // that was before it
        w.IsUnsure = false;
        Assert.NotNull(w.Due());
        w.Copied(2);
        Assert.Null(w.Due());
        Assert.False(await after.Task);
        w.IsUnsure = true;
        w.Add(p); // chosen by a person
        Assert.NotNull(w.Due());
        w.Done(true);
        w.IsUnsure = false;
        w.IsLocked = true;
        w.Add(p);
        now = 120_001;
        w.IsLocked = false;
        Assert.Null(w.Due());
    }

    [Fact]
    public void Old_code_pages_in_a_pipe()
    {
        var t = new Terminal { In = Stream.Null, Out = Stream.Null, Say = TextWriter.Null, OldEncoding = CodePagesEncodingProvider.Instance.GetEncoding(866) };
        string Read(params byte[] b) => Encoding.UTF8.GetString(t.Unify(b));
        Assert.Equal("привет", Read(0xaf, 0xe0, 0xa8, 0xa2, 0xa5, 0xe2));
        Assert.Equal("привет", Read(Encoding.UTF8.GetBytes("привет")));
        Assert.Equal("привет", Read([0xff, 0xfe, .. Utf16("привет")]));
        Assert.Equal("a", Read(0xef, 0xbb, 0xbf, 97));
        byte[] program = [0x4d, 0x5a, 0x90, 0, 3];
        Assert.Equal(program, t.Unify(program));
    }

    [Fact]
    public void Notifications()
    {
        var n = new Note("n1", "A <b> & \"c\"", "x\u0001\ny", [new("take", "Copy")]);
        var xml = System.Xml.Linq.XDocument.Parse(Toast.Xml(n)).Root!;
        Assert.Equal(["A <b> & \"c\"", "x\ny"], xml.Descendants("text").Select(t => t.Value));
        Assert.Equal(("n1", "take"), Toast.Parse((string)xml.Descendants("action").Single().Attribute("arguments")!));
        Assert.Equal(("n1", ""), Toast.Parse((string)xml.Attribute("launch")!));
        Assert.Null(xml.Attribute("scenario"));
        Assert.Contains("scenario=\"reminder\"", Toast.Xml(n with { Stays = true }));
        Assert.Contains("duration=\"long\"", Toast.Xml(n with { Stays = true, Buttons = [] }));
        Assert.Null(Toast.Parse("something else entirely"));
        Assert.Null(Toast.Parse(null));
    }

    [Fact]
    public void Bonjour_instances()
    {
        Assert.Equal("aBc", Instances.NameOf("aBc._syncliko-net._tcp.local"));
        Assert.Equal("aBc", Instances.NameOf("aBc._Syncliko-Net._tcp.local."));
        Assert.Null(Instances.NameOf("aBc._http._tcp.local"));
        Assert.Null(Instances.NameOf("._syncliko-net._tcp.local"));
        Assert.Equal("aBc", Instances.NameOf(Instances.FullName("aBc")));
        long now = 0;
        var i = new Instances(() => now);
        Assert.True(i.Seen("a"));
        Assert.False(i.Seen("a")); // the same from the other network card
        now = 1_500;
        Assert.True(i.Seen("a"));
        Assert.Empty(i.Due(2_000));
        now = 4_000;
        Assert.Equal(["a"], i.Due(2_000));
        Assert.Empty(i.Due(2_000));
        Assert.True(i.Lost("a"));
        Assert.False(i.Lost("a"));
        Assert.Empty(i.Due(0));

        // One that went without a word is forgotten after an hour, one that answers isn't.
        i.Seen("b");
        i.Seen("c");
        now += 3_000_000;
        i.Answered("c");
        i.Answered("nobody");
        Assert.Empty(i.Silent());
        now += 700_000;
        Assert.Equal(["b"], i.Silent());
        Assert.Equal(["c"], i.Due(0));
    }
}
