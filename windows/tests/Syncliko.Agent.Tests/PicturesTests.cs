using System.Buffers.Binary;
using System.IO.Compression;
using Xunit;

namespace Syncliko.Agent.Tests;

/// <summary>Reads what <see cref="Pictures.ToPng"/> writes: 8 bits, RGB or RGBA, without interlacing. In the agent Windows does that.</summary>
sealed class SmallDecoder : IDecoder
{
    public Pixels? Decode(byte[] file)
    {
        if (Pictures.TypeOf(file) != "image/png") return file is [0xff, 0xd8, ..] ? new Pixels(2, 1, [1, 2, 3, 255, 4, 5, 6, 255]) : null;
        int w = 0, h = 0, channels = 0;
        using var data = new MemoryStream();
        for (var at = 8; at < file.Length;)
        {
            var length = BinaryPrimitives.ReadInt32BigEndian(file.AsSpan(at));
            var kind = System.Text.Encoding.ASCII.GetString(file, at + 4, 4);
            var body = file.AsSpan(at + 8, length);
            if (kind == "IHDR") (w, h, channels) = (BinaryPrimitives.ReadInt32BigEndian(body), BinaryPrimitives.ReadInt32BigEndian(body[4..]), body[9] == 2 ? 3 : 4);
            if (kind == "IDAT") data.Write(body);
            at += 12 + length;
        }
        data.Position = 0;
        using var z = new ZLibStream(data, CompressionMode.Decompress);
        byte[] row = new byte[w * channels], above = new byte[w * channels], all = new byte[w * h * 4];
        for (var y = 0; y < h; y++)
        {
            (row, above) = (above, row);
            var filter = z.ReadByte();
            z.ReadExactly(row);
            for (var i = 0; i < row.Length; i++)
            {
                int a = i >= channels ? row[i - channels] : 0, b = above[i], c = i >= channels ? above[i - channels] : 0;
                row[i] += (byte)(filter switch { 0 => 0, 1 => a, 2 => b, 3 => (a + b) / 2, 4 => Pictures.Paeth(a, b, c), _ => throw new InvalidDataException() });
            }
            for (var x = 0; x < w; x++)
                (all[(y * w + x) * 4], all[(y * w + x) * 4 + 1], all[(y * w + x) * 4 + 2], all[(y * w + x) * 4 + 3]) = (row[x * channels + 2], row[x * channels + 1], row[x * channels], channels == 4 ? row[x * 4 + 3] : (byte)255);
        }
        Assert.Equal(-1, z.ReadByte());
        return new Pixels(w, h, all);
    }
}

public class PicturesTests
{
    internal static Pixels Sample(int w, int h, bool opaque = false)
    {
        var p = new Pixels(w, h, new byte[w * h * 4]);
        var random = new Random(w * 1000 + h);
        random.NextBytes(p.Bgra);
        // Half of it smooth, so that every filter gets its turn.
        for (var i = 0; i < p.Bgra.Length / 2; i++) p.Bgra[i] = (byte)(i / 4 % w + i % 4 * 9);
        if (opaque) for (var i = 3; i < p.Bgra.Length; i += 4) p.Bgra[i] = 255; else p.Bgra[3] = 7;
        return p;
    }

    static void Same(Pixels a, Pixels? b) { Assert.NotNull(b); Assert.Equal((a.Width, a.Height), (b.Width, b.Height)); Assert.Equal(a.Bgra, b.Bgra); }

    [Theory]
    [InlineData(1, 1)] [InlineData(3, 2)] [InlineData(33, 17)] [InlineData(200, 90)]
    public void Png_and_Dib_keep_every_pixel(int w, int h)
    {
        foreach (var opaque in new[] { true, false })
        {
            var p = Sample(w, h, opaque);
            var png = Pictures.ToPng(p);
            Assert.Equal("image/png", Pictures.TypeOf(png));
            Same(p, new SmallDecoder().Decode(png));
            Same(p, Pictures.FromDib(Pictures.ToDibV5(p)));
        }
    }

    /// <summary>For a look with other programs: SYNCLIKO_PICTURES names a folder.</summary>
    [Fact]
    public void For_other_programs()
    {
        if (Environment.GetEnvironmentVariable("SYNCLIKO_PICTURES") is not { Length: > 0 } folder) return;
        File.WriteAllBytes(Path.Combine(folder, "sample.png"), Pictures.ToPng(Sample(200, 90)));
        File.WriteAllBytes(Path.Combine(folder, "sample.bgra"), Sample(200, 90).Bgra);
        foreach (var size in new[] { 16, 20, 24, 32, 256 })
            foreach (var (light, paused) in new[] { (true, false), (false, false), (true, true) })
                File.WriteAllBytes(Path.Combine(folder, $"mark-{size}-{(light ? "light" : "dark")}{(paused ? "-paused" : "")}.png"), Pictures.ToPng(Mark.Draw(size, light, paused)));
        // A bitmap file is this header and a DIB.
        var dib = Pictures.ToDibV5(Sample(200, 90, opaque: true));
        var head = new byte[14];
        (head[0], head[1]) = ((byte)'B', (byte)'M');
        BinaryPrimitives.WriteInt32LittleEndian(head.AsSpan(2), 14 + dib.Length);
        BinaryPrimitives.WriteInt32LittleEndian(head.AsSpan(10), 14 + 124);
        File.WriteAllBytes(Path.Combine(folder, "sample.bmp"), [.. head, .. dib]);
        File.WriteAllBytes(Path.Combine(folder, "sample-opaque.bgra"), Sample(200, 90, opaque: true).Bgra);
    }

    static byte[] Dib(int width, int height, int bits, uint packing, uint colours, byte[] rest)
    {
        var b = new byte[40 + rest.Length];
        BinaryPrimitives.WriteInt32LittleEndian(b, 40);
        BinaryPrimitives.WriteInt32LittleEndian(b.AsSpan(4), width);
        BinaryPrimitives.WriteInt32LittleEndian(b.AsSpan(8), height);
        b[12] = 1;
        b[14] = (byte)bits;
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(16), packing);
        BinaryPrimitives.WriteUInt32LittleEndian(b.AsSpan(32), colours);
        rest.CopyTo(b, 40);
        return b;
    }

    [Fact]
    public void Old_kinds_of_Dib()
    {
        // 24 bits, rows from the bottom, padded to four bytes
        Same(new(1, 2, [4, 5, 6, 255, 1, 2, 3, 255]), Pictures.FromDib(Dib(1, 2, 24, 0, 0, [1, 2, 3, 0, 4, 5, 6, 0])));
        // from the top
        Same(new(1, 2, [1, 2, 3, 255, 4, 5, 6, 255]), Pictures.FromDib(Dib(1, -2, 24, 0, 0, [1, 2, 3, 0, 4, 5, 6, 0])));
        // 32 bits, whose fourth byte nobody has filled in, and with transparency
        Same(new(2, 1, [1, 2, 3, 255, 4, 5, 6, 255]), Pictures.FromDib(Dib(2, 1, 32, 0, 0, [1, 2, 3, 0, 4, 5, 6, 0])));
        Same(new(2, 1, [1, 2, 3, 0, 4, 5, 6, 9]), Pictures.FromDib(Dib(2, 1, 32, 0, 0, [1, 2, 3, 0, 4, 5, 6, 9])));
        // the masks behind the short header: red first
        Same(new(1, 1, [3, 2, 1, 255]), Pictures.FromDib(Dib(1, 1, 32, 3, 0, [255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255, 0, 1, 2, 3, 0])));
        // 16 bits: 5-5-5, and 5-6-5 by masks
        Same(new(2, 1, [0, 0, 255, 255, 255, 0, 0, 255]), Pictures.FromDib(Dib(2, 1, 16, 0, 0, [0x00, 0x7c, 0x1f, 0x00])));
        Same(new(2, 1, [0, 255, 0, 255, 255, 255, 255, 255]), Pictures.FromDib(Dib(2, 1, 16, 3, 0, [0x00, 0xf8, 0, 0, 0xe0, 0x07, 0, 0, 0x1f, 0, 0, 0, 0xe0, 0x07, 0xff, 0xff])));
        // palettes of 2 of 256, 16 and 2 colours
        Same(new(3, 1, [7, 8, 9, 255, 1, 2, 3, 255, 7, 8, 9, 255]), Pictures.FromDib(Dib(3, 1, 8, 0, 2, [1, 2, 3, 0, 7, 8, 9, 0, 1, 0, 1, 0])));
        Same(new(3, 1, [7, 8, 9, 255, 1, 2, 3, 255, 7, 8, 9, 255]), Pictures.FromDib(Dib(3, 1, 4, 0, 2, [1, 2, 3, 0, 7, 8, 9, 0, 0x10, 0x10, 0, 0])));
        Same(new(3, 1, [7, 8, 9, 255, 1, 2, 3, 255, 7, 8, 9, 255]), Pictures.FromDib(Dib(3, 1, 1, 0, 0, [1, 2, 3, 0, 7, 8, 9, 0, 0b1010_0000, 0, 0, 0])));
    }

    [Fact]
    public void Damaged_Dibs_are_refused()
    {
        var good = Pictures.ToDibV5(Sample(5, 4));
        for (var n = 0; n < good.Length; n++) Assert.Null(Pictures.FromDib(good.AsSpan(0, n)));
        Assert.Null(Pictures.FromDib(Dib(1 << 30, 1 << 30, 32, 0, 0, new byte[100])));
        Assert.Null(Pictures.FromDib(Dib(0, 1, 32, 0, 0, new byte[100])));
        Assert.Null(Pictures.FromDib(Dib(1, int.MinValue, 32, 0, 0, new byte[100])));
        Assert.Null(Pictures.FromDib(Dib(1, 1, 8, 0, uint.MaxValue, new byte[100])));
        Assert.Null(Pictures.FromDib(Dib(1, 1, 32, 0, uint.MaxValue, new byte[100])));
        Assert.Null(Pictures.FromDib(Dib(1, 1, 8, 1, 0, new byte[2000]))); // run lengths
        var random = new Random(1);
        for (var i = 0; i < 20_000; i++)
        {
            var bad = good.ToArray();
            for (var k = random.Next(1, 5); k > 0; k--) bad[random.Next(124)] = (byte)random.Next(256);
            Pictures.FromDib(bad); // must not throw
        }
    }

    [Fact]
    public void Photos_are_turned_upright()
    {
        // 3 × 2:  a b c / d e f
        var p = new Pixels(3, 2, [.. "abcdef".SelectMany(c => new[] { (byte)c, (byte)0, (byte)0, (byte)255 })]);
        string Turn(int o) { var u = Pictures.Upright(p, o); return $"{u.Width}x{u.Height} " + string.Concat(Enumerable.Range(0, 6).Select(i => (char)u.Bgra[i * 4])); }
        Assert.Equal(["3x2 abcdef", "3x2 cbafed", "3x2 fedcba", "3x2 defabc", "2x3 adbecf", "2x3 daebfc", "2x3 fcebda", "2x3 cfbead"], Enumerable.Range(1, 8).Select(Turn));
    }

    [Fact]
    public void Orientation_from_Exif()
    {
        byte[] little = [(byte)'I', (byte)'I', 42, 0, 8, 0, 0, 0, 2, 0, 0x0f, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x12, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0];
        byte[] big = [(byte)'M', (byte)'M', 0, 42, 0, 0, 0, 8, 0, 1, 1, 0x12, 0, 3, 0, 0, 0, 1, 0, 8, 0, 0];
        byte[] Jpeg(byte[] tiff) => [0xff, 0xd8, 0xff, 0xe0, 0, 4, 1, 2, 0xff, 0xe1, 0, (byte)(tiff.Length + 8), .. "Exif\0\0"u8, .. tiff, 0xff, 0xda];
        Assert.Equal(6, Pictures.Orientation(Jpeg(little)));
        Assert.Equal(8, Pictures.Orientation(Jpeg(big)));
        Assert.Equal(1, Pictures.Orientation([0xff, 0xd8, 0xff, 0xda, 0, 0]));
        for (var n = 0; n < Jpeg(little).Length; n++) Assert.InRange(Pictures.Orientation(Jpeg(little).AsSpan(0, n)), 1, 8);
    }

    [Fact]
    public void The_mark()
    {
        var p = Mark.Draw(16, light: true, paused: false);
        int Alpha(int x, int y) => p.Bgra[(y * 16 + x) * 4 + 3];
        Assert.Equal((0, 0, 0), (Alpha(0, 0), Alpha(15, 15), Alpha(15, 0)));
        // As an S the mark looks the same upside down.
        for (var y = 0; y < 16; y++) for (var x = 0; x < 16; x++) Assert.InRange(Alpha(x, y) - Alpha(15 - x, 15 - y), -8, 8);
        Assert.True(Alpha(8, 8) > 200);
        Assert.Equal(102, Mark.Draw(16, true, true).Bgra.Where((_, i) => i % 4 == 3).Max());
        var icon = Mark.ToIcon(p);
        Assert.Equal((40 + 16 * 16 * 4 + 16 * 4, 32), (icon.Length, BinaryPrimitives.ReadInt32LittleEndian(icon.AsSpan(8))));
    }
}
