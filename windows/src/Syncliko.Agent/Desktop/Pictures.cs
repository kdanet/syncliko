using System.Buffers.Binary;
using System.IO.Compression;

namespace Syncliko.Agent;

/// <summary>A picture in memory: rows from the top, four bytes per pixel in the order blue, green, red, alpha, the colour not multiplied by alpha.</summary>
sealed record Pixels(int Width, int Height, byte[] Bgra)
{
    /// <summary>More than this stays a file: 256 MB in memory for a clipboard is enough.</summary>
    public const long Most = 64L * 1024 * 1024;

    public static bool Fits(long width, long height) => width is > 0 and <= 100_000 && height is > 0 and <= 100_000 && width * height <= Most;

    public bool IsOpaque
    {
        get
        {
            for (var i = 3; i < Bgra.Length; i += 4) if (Bgra[i] != 255) return false;
            return true;
        }
    }
}

/// <summary>What a program can do with pictures that this one leaves to Windows.</summary>
interface IDecoder
{
    /// <summary>A PNG or JPEG. Null: damaged or too large.</summary>
    Pixels? Decode(byte[] file);
}

/// <summary>PNG and the bitmaps of the Windows clipboard (DIB). Small enough to have here, and testable on any system.</summary>
static class Pictures
{
    static ReadOnlySpan<byte> PngStart => [0x89, (byte)'P', (byte)'N', (byte)'G', 13, 10, 26, 10];

    /// <summary>By the first bytes; null if it is neither PNG nor JPEG.</summary>
    public static string? TypeOf(ReadOnlySpan<byte> file) =>
        file.StartsWith(PngStart) ? "image/png" : file.StartsWith((ReadOnlySpan<byte>)[0xff, 0xd8, 0xff]) ? "image/jpeg" : null;

    // ---- PNG

    public static byte[] ToPng(Pixels p)
    {
        var channels = p.IsOpaque ? 3 : 4;
        using var file = new MemoryStream();
        file.Write(PngStart);
        Span<byte> head = stackalloc byte[13];
        BinaryPrimitives.WriteInt32BigEndian(head, p.Width);
        BinaryPrimitives.WriteInt32BigEndian(head[4..], p.Height);
        (head[8], head[9]) = (8, (byte)(channels == 3 ? 2 : 6)); // 8 bits; RGB or RGBA
        Chunk(file, "IHDR"u8, head);
        using var packed = new MemoryStream();
        using (var z = new ZLibStream(packed, CompressionLevel.Optimal, leaveOpen: true)) Filter(p, channels, z);
        Chunk(file, "IDAT"u8, packed.GetBuffer().AsSpan(0, (int)packed.Length));
        Chunk(file, "IEND"u8, []);
        return file.ToArray();
    }

    /// <summary>Rows as differences from their neighbours, which pack far better. For each row the filter with the smallest sum, as the PNG
    /// specification advises.</summary>
    static void Filter(Pixels p, int channels, Stream to)
    {
        var length = p.Width * channels;
        byte[] row = new byte[length], above = new byte[length];
        var tries = new byte[5][];
        for (var f = 0; f < 5; f++) (tries[f] = new byte[length + 1])[0] = (byte)f;
        for (var y = 0; y < p.Height; y++)
        {
            (row, above) = (above, row);
            for (int x = 0, from = y * p.Width * 4, at = 0; x < p.Width; x++, from += 4)
            {
                row[at++] = p.Bgra[from + 2];
                row[at++] = p.Bgra[from + 1];
                row[at++] = p.Bgra[from];
                if (channels == 4) row[at++] = p.Bgra[from + 3];
            }
            var (best, least) = (0, long.MaxValue);
            for (var f = 0; f < 5; f++)
            {
                var t = tries[f];
                long sum = 0;
                for (var i = 0; i < length; i++)
                {
                    int a = i >= channels ? row[i - channels] : 0, b = above[i], c = i >= channels ? above[i - channels] : 0;
                    var d = (byte)(row[i] - f switch { 0 => 0, 1 => a, 2 => b, 3 => (a + b) / 2, _ => Paeth(a, b, c) });
                    t[i + 1] = d;
                    sum += d < 128 ? d : 256 - d;
                }
                if (sum < least) (best, least) = (f, sum);
            }
            to.Write(tries[best]);
        }
    }

    internal static int Paeth(int a, int b, int c)
    {
        var p = a + b - c;
        int pa = Math.Abs(p - a), pb = Math.Abs(p - b), pc = Math.Abs(p - c);
        return pa <= pb && pa <= pc ? a : pb <= pc ? b : c;
    }

    static readonly uint[] Table = [.. Enumerable.Range(0, 256).Select(n => { var c = (uint)n; for (var k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xedb88320 ^ c >> 1 : c >> 1; return c; })];

    static uint Crc(uint crc, ReadOnlySpan<byte> bytes)
    {
        foreach (var b in bytes) crc = Table[(crc ^ b) & 255] ^ crc >> 8;
        return crc;
    }

    static void Chunk(Stream to, ReadOnlySpan<byte> kind, ReadOnlySpan<byte> data)
    {
        Span<byte> number = stackalloc byte[4];
        BinaryPrimitives.WriteInt32BigEndian(number, data.Length);
        to.Write(number);
        to.Write(kind);
        to.Write(data);
        BinaryPrimitives.WriteUInt32BigEndian(number, ~Crc(Crc(uint.MaxValue, kind), data));
        to.Write(number);
    }

    // ---- DIB: a header, perhaps masks or a palette, and rows from the bottom, each padded to four bytes

    const int V5 = 124;

    /// <summary>For CF_DIBV5, the only bitmap on the clipboard with transparency. Windows makes CF_DIB and CF_BITMAP from it for older programs.</summary>
    public static byte[] ToDibV5(Pixels p)
    {
        var dib = new byte[V5 + p.Bgra.Length];
        var h = dib.AsSpan(0, V5);
        void Put(Span<byte> to, int at, uint value) => BinaryPrimitives.WriteUInt32LittleEndian(to[at..], value);
        Put(h, 0, V5);
        Put(h, 4, (uint)p.Width);
        Put(h, 8, (uint)p.Height);
        Put(h, 12, 1 | 32 << 16); // planes, bits per pixel
        Put(h, 16, 3); // BI_BITFIELDS
        Put(h, 20, (uint)p.Bgra.Length);
        Put(h, 24, 3780); // 96 dpi in pixels per metre
        Put(h, 28, 3780);
        Put(h, 40, 0x00ff0000);
        Put(h, 44, 0x0000ff00);
        Put(h, 48, 0x000000ff);
        Put(h, 52, 0xff000000);
        Put(h, 56, 0x73524742); // sRGB
        Put(h, 108, 4); // LCS_GM_IMAGES
        var stride = p.Width * 4;
        for (var y = 0; y < p.Height; y++) p.Bgra.AsSpan(y * stride, stride).CopyTo(dib.AsSpan(V5 + (p.Height - 1 - y) * stride));
        return dib;
    }

    /// <summary>Null: damaged, too large, or packed in a way nobody uses on the clipboard.</summary>
    public static Pixels? FromDib(ReadOnlySpan<byte> dib)
    {
        if (dib.Length < 40) return null;
        static uint U(ReadOnlySpan<byte> b, int at) => BinaryPrimitives.ReadUInt32LittleEndian(b[at..]);
        var (size, width, high) = (U(dib, 0), (long)(int)U(dib, 4), (long)(int)U(dib, 8));
        var (bits, packing, colours) = (BinaryPrimitives.ReadUInt16LittleEndian(dib[14..]), U(dib, 16), U(dib, 32));
        var height = Math.Abs(high); // negative: rows from the top
        if (size < 40 || size > 256 || size > dib.Length || !Pixels.Fits(width, height)) return null;
        // BI_RGB; BI_BITFIELDS and BI_ALPHABITFIELDS say where in a pixel the colours are
        if (packing is not (0 or 3 or 6) || packing != 0 && bits is not (16 or 32)) return null;

        var at = (long)size;
        uint red, green, blue, alpha = 0;
        if (packing != 0)
        {
            // Since the second version of the header the masks are part of it.
            var inside = size >= 52;
            var count = packing == 6 ? 4 : 3;
            if (!inside) at += count * 4;
            if (dib.Length < Math.Max(at, 56)) return null;
            (red, green, blue) = (U(dib, 40), U(dib, 44), U(dib, 48));
            if (inside ? size >= 56 : count == 4) alpha = U(dib, 52);
        }
        else if (bits == 16) (red, green, blue) = (0x7c00, 0x03e0, 0x001f);
        // The top byte should mean nothing here, but many programs keep transparency in it.
        else (red, green, blue, alpha) = (0xff0000, 0xff00, 0xff, bits == 32 ? 0xff000000 : 0);

        var entries = bits <= 8 ? colours == 0 ? 1L << bits : colours : packing == 0 ? colours : 0;
        if (entries > 256 && bits <= 8) return null;
        var palette = at;
        at += entries * 4;
        var stride = (width * bits + 31) / 32 * 4;
        if (bits is not (1 or 4 or 8 or 16 or 24 or 32) || at + stride * height > dib.Length) return null;

        var p = new Pixels((int)width, (int)height, new byte[width * height * 4]);
        var to = 0;
        var seen = false;
        for (var y = 0; y < height; y++)
        {
            var row = dib.Slice((int)(at + (high < 0 ? y : height - 1 - y) * stride), (int)stride);
            for (var x = 0; x < width; x++, to += 4)
            {
                if (bits <= 8)
                {
                    var i = bits switch { 8 => row[x], 4 => row[x / 2] >> (x % 2 == 0 ? 4 : 0) & 15, _ => row[x / 8] >> (7 - x % 8) & 1 };
                    if (i < entries) dib.Slice((int)palette + i * 4, 3).CopyTo(p.Bgra.AsSpan(to));
                    p.Bgra[to + 3] = 255;
                    continue;
                }
                var v = bits switch { 16 => BinaryPrimitives.ReadUInt16LittleEndian(row[(x * 2)..]), 24 => (uint)(row[x * 3] | row[x * 3 + 1] << 8 | row[x * 3 + 2] << 16), _ => U(row, x * 4) };
                (p.Bgra[to], p.Bgra[to + 1], p.Bgra[to + 2]) = (Part(v, blue), Part(v, green), Part(v, red));
                var a = alpha == 0 ? (byte)255 : Part(v, alpha);
                seen |= a != 0;
                p.Bgra[to + 3] = a;
            }
        }
        // Nobody copies an invisible picture: these programs just left the byte at zero.
        if (alpha != 0 && !seen) for (var i = 3; i < p.Bgra.Length; i += 4) p.Bgra[i] = 255;
        return p;
    }

    static byte Part(uint value, uint mask)
    {
        if (mask == 0) return 0;
        var shift = System.Numerics.BitOperations.TrailingZeroCount(mask);
        var most = mask >> shift;
        if (most == 255) return (byte)(value >> shift);
        return (byte)(((ulong)(value & mask) >> shift) * 255 / most);
    }

    // ---- JPEG: photos lie on their side and say so

    /// <summary>The orientation of a JPEG, 1 to 8, as its camera wrote it (EXIF). 1 is upright.</summary>
    public static int Orientation(ReadOnlySpan<byte> jpeg)
    {
        for (var at = 2; at + 4 <= jpeg.Length && jpeg[at] == 0xff && jpeg[at + 1] is not (0xda or 0xd9);)
        {
            var length = BinaryPrimitives.ReadUInt16BigEndian(jpeg[(at + 2)..]);
            if (length < 2 || at + 2 + length > jpeg.Length) return 1;
            var part = jpeg.Slice(at + 4, length - 2);
            if (jpeg[at + 1] == 0xe1 && part.StartsWith("Exif\0\0"u8)) return OfTiff(part[6..]);
            at += 2 + length;
        }
        return 1;
    }

    static int OfTiff(ReadOnlySpan<byte> t)
    {
        if (t.Length < 8) return 1;
        var little = t[0] == 'I';
        ushort Short(ReadOnlySpan<byte> b) => little ? BinaryPrimitives.ReadUInt16LittleEndian(b) : BinaryPrimitives.ReadUInt16BigEndian(b);
        var first = little ? BinaryPrimitives.ReadUInt32LittleEndian(t[4..]) : BinaryPrimitives.ReadUInt32BigEndian(t[4..]);
        if (first > t.Length - 2) return 1;
        var entries = t[(int)first..];
        var count = Short(entries);
        for (var i = 0; i < count && 2 + (i + 1) * 12 <= entries.Length; i++)
        {
            var e = entries.Slice(2 + i * 12, 12);
            if (Short(e) == 0x0112) return Short(e[8..]) is >= 1 and <= 8 and var o ? o : 1;
        }
        return 1;
    }

    public static Pixels Upright(Pixels p, int orientation)
    {
        if (orientation is < 2 or > 8) return p;
        var (w, h) = orientation >= 5 ? (p.Height, p.Width) : (p.Width, p.Height);
        var to = new byte[p.Bgra.Length];
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var (sx, sy) = orientation switch
                {
                    2 => (w - 1 - x, y), 3 => (w - 1 - x, h - 1 - y), 4 => (x, h - 1 - y),
                    5 => (y, x), 6 => (y, w - 1 - x), 7 => (h - 1 - y, w - 1 - x), _ => (h - 1 - y, x),
                };
                p.Bgra.AsSpan((sy * p.Width + sx) * 4, 4).CopyTo(to.AsSpan((y * w + x) * 4));
            }
        return new Pixels(w, h, to);
    }
}
