using System.Text;
using Syncliko.Client;

public class QrCodeTests
{
    /// <summary>Made with the Rust crate qrcode 0.14.1, which the Linux window uses: version, text, rows of modules in hex.</summary>
    [Fact]
    public void SameAsTheRustCrate()
    {
        var lines = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "qrcodes.txt"));
        Assert.Equal(10, lines.Length);
        foreach (var line in lines)
        {
            var p = line.Split(' ');
            Assert.Equal(int.Parse(p[0]), QrCode.Encode(p[1])!.Version);
            // The crate weighs the masks a little differently from the standard; any of them is right.
            var all = Enumerable.Range(0, 8).Select(m => QrCode.Encode(p[1], m)!).Select(q => string.Join('/', Enumerable.Range(0, q.Size).Select(y => Row(q, y))));
            Assert.Single(all, p[2]);
        }
    }

    static string Row(QrCode q, int y) => string.Concat(Enumerable.Range(0, (q.Size + 3) / 4).Select(i =>
        Enumerable.Range(4 * i, 4).Aggregate(0, (d, x) => d << 1 | (x < q.Size && q[x, y] ? 1 : 0)).ToString("x")));

    [Fact]
    public void EveryLengthReadsBack()
    {
        var versions = new HashSet<int>();
        for (var n = 0; n <= 412; n++)
        {
            var text = string.Concat(Enumerable.Range(0, n).Select(i => (char)(33 + (i * 31 + n) % 94)));
            var q = QrCode.Encode(text);
            Assert.NotNull(q);
            versions.Add(q.Version);
            Assert.Equal(text, QrReader.Read(q));
        }
        Assert.Equal(Enumerable.Range(1, 15), versions.Order());
    }

    [Fact]
    public void Utf8() => Assert.Equal("Пиксель 11", QrReader.Read(QrCode.Encode("Пиксель 11")!));

    [Fact]
    public void TooLong() => Assert.Null(QrCode.Encode(new string('a', 413)));

    [Fact]
    public void ThePathPaintsTheDarkModules()
    {
        var q = QrCode.Encode("syncliko://pair/ABC")!;
        var seen = new bool[q.Size, q.Size];
        var path = q.ToPath();
        Assert.StartsWith("F1 M0,0H7V1H0Z", path);
        foreach (var r in path[3..].Split('Z', StringSplitOptions.RemoveEmptyEntries))
        {
            var n = r.Split('M', ',', 'H', 'V').Skip(1).Select(int.Parse).ToArray(); // x, y, right, bottom, x
            Assert.Equal((n[0], n[1] + 1), (n[4], n[3]));
            for (var x = n[0]; x < n[2]; x++) { Assert.False(seen[x, n[1]]); seen[x, n[1]] = true; }
        }
        for (var y = 0; y < q.Size; y++) for (var x = 0; x < q.Size; x++) Assert.Equal(q[x, y], seen[x, y]);
    }
}

/// <summary>Reads a code, written apart from the encoder: field arithmetic by tables, the check by syndromes, patterns by rule.</summary>
static class QrReader
{
    // Total bytes, check bytes per block and blocks at level M, from table 9 of the standard.
    static readonly (int Total, int Check, int Blocks)[] Table =
    [
        (26, 10, 1), (44, 16, 1), (70, 26, 1), (100, 18, 2), (134, 24, 2), (172, 16, 4), (196, 18, 4), (242, 22, 4), (292, 22, 5), (346, 26, 5),
        (404, 30, 5), (466, 22, 8), (532, 22, 9), (581, 24, 9), (655, 24, 10),
    ];

    public static string Read(QrCode q)
    {
        var n = q.Size;
        var version = (n - 17) / 4;

        // Both copies of the format, most significant bit first.
        (int X, int Y)[] one = [(0, 8), (1, 8), (2, 8), (3, 8), (4, 8), (5, 8), (7, 8), (8, 8), (8, 7), (8, 5), (8, 4), (8, 3), (8, 2), (8, 1), (8, 0)];
        (int X, int Y)[] two = [(8, n - 1), (8, n - 2), (8, n - 3), (8, n - 4), (8, n - 5), (8, n - 6), (8, n - 7), (n - 8, 8), (n - 7, 8), (n - 6, 8), (n - 5, 8), (n - 4, 8), (n - 3, 8), (n - 2, 8), (n - 1, 8)];
        var format = Bits(q, one);
        Assert.Equal(format, Bits(q, two));
        format ^= 0b101010000010010;
        Assert.Equal(0, Divide(format, 0b10100110111, 10));
        Assert.Equal(0, format >> 13); // level M
        var mask = format >> 10 & 7;

        if (version >= 7)
        {
            var v = Bits(q, [.. Enumerable.Range(0, 18).Reverse().Select(i => (n - 11 + i % 3, i / 3))]);
            Assert.Equal(v, Bits(q, [.. Enumerable.Range(0, 18).Reverse().Select(i => (i / 3, n - 11 + i % 3))]));
            Assert.Equal(version, v >> 12);
            Assert.Equal(0, Divide(v, 0b1111100100101, 12));
        }

        var bits = new List<bool>();
        var columns = Enumerable.Range(0, n).Where(x => x != 6).Reverse().Chunk(2).ToArray();
        for (var c = 0; c < columns.Length; c++)
            foreach (var y in c % 2 == 0 ? Enumerable.Range(0, n).Reverse() : Enumerable.Range(0, n))
                foreach (var x in columns[c])
                    if (!IsPattern(x, y, n, version)) bits.Add(q[x, y] ^ Masked(mask, y, x));
        var (total, check, blocks) = Table[version - 1];
        Assert.InRange(bits.Count - total * 8, 0, 7);
        var words = bits.Chunk(8).Take(total).Select(b => (byte)b.Aggregate(0, (a, d) => a * 2 + (d ? 1 : 0))).ToArray();

        // Undo the shuffling.
        int data = total - check * blocks, small = data / blocks, big = data % blocks;
        var parts = Enumerable.Range(0, blocks).Select(_ => new List<byte>()).ToArray();
        var at = 0;
        for (var i = 0; i < small; i++) foreach (var p in parts) p.Add(words[at++]);
        foreach (var p in parts.Skip(blocks - big)) p.Add(words[at++]);
        var message = parts.SelectMany(p => p).ToArray();
        for (var i = 0; i < check; i++) foreach (var p in parts) p.Add(words[at++]);
        foreach (var p in parts) for (var i = 0; i < check; i++) Assert.Equal(0, Value(p, i));

        var stream = string.Concat(message.Select(b => Convert.ToString(b, 2).PadLeft(8, '0')));
        Assert.Equal("0100", stream[..4]);
        var bitsOfLength = version <= 9 ? 8 : 16;
        var length = Convert.ToInt32(stream.Substring(4, bitsOfLength), 2);
        var text = Enumerable.Range(0, length).Select(i => Convert.ToByte(stream.Substring(4 + bitsOfLength + 8 * i, 8), 2)).ToArray();
        // After the text: four zeros at most, zeros up to a byte, then EC and 11 in turn.
        var rest = stream[(4 + bitsOfLength + 8 * length)..];
        Assert.DoesNotContain('1', rest[..Math.Min(4, rest.Length)]);
        var padding = string.Concat(Enumerable.Repeat("1110110000010001", data));
        if (rest.Length > 4) Assert.StartsWith(rest[4..], padding);
        return Encoding.UTF8.GetString(text);
    }

    static int Bits(QrCode q, (int X, int Y)[] places) => places.Aggregate(0, (a, p) => a * 2 + (q[p.X, p.Y] ? 1 : 0));

    static int Divide(int value, int by, int degree)
    {
        for (var i = 31 - degree - 1; i >= 0; i--) if ((value >> i + degree & 1) != 0) value ^= by << i;
        return value;
    }

    static bool IsPattern(int x, int y, int n, int version)
    {
        if (x == 6 || y == 6 || x < 9 && y < 9 || x >= n - 8 && y < 9 || x < 9 && y >= n - 8) return true;
        if (version >= 7 && (x < 6 && y >= n - 11 || y < 6 && x >= n - 11)) return true;
        if (version == 1) return false;
        // Centres are evenly spaced back from the last one, and the gap that differs is the first.
        var count = version / 7 + 2;
        var last = n - 7;
        var gap = count == 2 ? last - 6 : (int)Math.Ceiling((last - 6) / (double)(count - 1) / 2) * 2;
        var centres = Enumerable.Range(0, count - 1).Select(i => last - i * gap).Append(6).ToArray();
        return centres.Any(a => centres.Any(b => Math.Abs(x - a) <= 2 && Math.Abs(y - b) <= 2 && !(a == 6 && b == 6 || a == 6 && b == last || a == last && b == 6)));
    }

    /// <summary>i is the row and j the column, as in the standard.</summary>
    static bool Masked(int mask, int i, int j) => 0 == mask switch
    {
        0b000 => (i + j) % 2,
        0b001 => i % 2,
        0b010 => j % 3,
        0b011 => (i + j) % 3,
        0b100 => (i / 2 + j / 3) % 2,
        0b101 => i * j % 2 + i * j % 3,
        0b110 => (i * j % 2 + i * j % 3) % 2,
        _ => ((i + j) % 2 + i * j % 3) % 2,
    };

    static readonly int[] Exp = new int[510], Log = new int[256];

    static QrReader()
    {
        for (int i = 0, x = 1; i < 255; i++) { Exp[i] = Exp[i + 255] = x; Log[x] = i; x *= 2; if (x > 255) x ^= 285; }
    }

    /// <summary>The block as a polynomial at the point 2^power: zero if nothing is damaged.</summary>
    static int Value(List<byte> block, int power) => block.Aggregate(0, (a, b) => (a == 0 ? 0 : Exp[Log[a] + power]) ^ b);
}
