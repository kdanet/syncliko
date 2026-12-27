using System.Text;

namespace Syncliko.Client;

/// <summary>
/// A QR code for an invite (ISO/IEC 18004): byte mode, error correction level M, versions 1 to 15. That is up to 412 bytes, about
/// twice as much as an invite with four addresses needs.
/// </summary>
public sealed class QrCode
{
    const int MaxVersion = 15;
    // By version, starting with 1.
    static readonly int[] CheckBytes = [10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24];
    static readonly int[] Blocks = [1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10];
    static readonly int[] TotalBytes = [26, 44, 70, 100, 134, 172, 196, 242, 292, 346, 404, 466, 532, 581, 655];
    static readonly int[][] Alignment = [[], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50], [6, 30, 54], [6, 32, 58], [6, 34, 62], [6, 26, 46, 66], [6, 26, 48, 70]];

    readonly bool[,] _dark;
    /// <summary>Patterns that carry no data: the mask leaves them alone.</summary>
    readonly bool[,] _fixed;

    public int Version { get; }
    public int Mask { get; }
    /// <summary>Modules per side, without the quiet zone of 4 on each side.</summary>
    public int Size { get; }
    public bool this[int x, int y] => _dark[x, y];

    /// <summary>Null if the text is too long.</summary>
    public static QrCode? Encode(string text) => Encode(text, null);

    /// <param name="mask">for tests; by itself the encoder takes the one that is easiest to read</param>
    internal static QrCode? Encode(string text, int? mask)
    {
        var data = Encoding.UTF8.GetBytes(text);
        for (var v = 1; v <= MaxVersion; v++) if (Words(v, data) is { } words) return new QrCode(v, Interleave(v, words), mask);
        return null;
    }

    QrCode(int version, byte[] words, int? mask)
    {
        Version = version;
        Size = 17 + 4 * version;
        _dark = new bool[Size, Size];
        _fixed = new bool[Size, Size];
        DrawPatterns();
        DrawWords(words);
        var best = int.MaxValue;
        for (var m = 0; m < 8; m++)
        {
            ApplyMask(m);
            DrawFormat(m);
            var p = Penalty();
            if (mask is null ? p < best : m == mask) (best, Mask) = (p, m);
            ApplyMask(m); // the second time takes it off
        }
        ApplyMask(Mask);
        DrawFormat(Mask);
    }

    /// <summary>The dark modules as the data of a XAML path, one unit per module. Runs of a row are one rectangle.</summary>
    public string ToPath()
    {
        var s = new StringBuilder("F1 ");
        for (var y = 0; y < Size; y++)
            for (var x = 0; x < Size; x++)
            {
                if (!_dark[x, y]) continue;
                var from = x;
                while (x < Size && _dark[x, y]) x++;
                s.Append($"M{from},{y}H{x}V{y + 1}H{from}Z");
            }
        return s.ToString();
    }

    /// <summary>Mode, length, data and padding; null if they don't fit this version.</summary>
    static byte[]? Words(int version, byte[] data)
    {
        var capacity = TotalBytes[version - 1] - CheckBytes[version - 1] * Blocks[version - 1];
        var lengthBits = version < 10 ? 8 : 16;
        if (4 + lengthBits + data.Length * 8 > capacity * 8 || data.Length >= 1 << lengthBits) return null;
        var words = new byte[capacity];
        var at = 0;
        void Put(int value, int bits) { while (bits-- > 0) { if ((value >> bits & 1) != 0) words[at / 8] |= (byte)(0x80 >> at % 8); at++; } }
        Put(0b0100, 4);
        Put(data.Length, lengthBits);
        foreach (var b in data) Put(b, 8);
        // The terminator of up to 4 zero bits and the zeros up to a whole byte are there already.
        var used = Math.Min((at + 4 + 7) / 8, capacity);
        for (var i = used; i < capacity; i++) words[i] = (byte)((i - used) % 2 == 0 ? 0xEC : 0x11);
        return words;
    }

    /// <summary>Splits the data into blocks, adds the check bytes of each and shuffles them, so that a stain harms every block a little.</summary>
    static byte[] Interleave(int version, byte[] words)
    {
        int blocks = Blocks[version - 1], check = CheckBytes[version - 1], shortSize = words.Length / blocks, longOnes = words.Length % blocks;
        var data = new byte[blocks][];
        for (int i = 0, at = 0; i < blocks; i++)
        {
            var n = shortSize + (i >= blocks - longOnes ? 1 : 0);
            data[i] = words[at..(at + n)];
            at += n;
        }
        var checks = Array.ConvertAll(data, d => Remainder(d, check));
        var all = new List<byte>(TotalBytes[version - 1]);
        for (var i = 0; i <= shortSize; i++) foreach (var d in data) if (i < d.Length) all.Add(d[i]);
        for (var i = 0; i < check; i++) foreach (var c in checks) all.Add(c[i]);
        return [.. all];
    }

    /// <summary>Reed-Solomon: the remainder of data · x^count by the polynomial with the roots 2^0 … 2^(count-1).</summary>
    static byte[] Remainder(byte[] data, int count)
    {
        var divisor = new byte[count]; // without its leading 1
        divisor[^1] = 1;
        byte root = 1;
        for (var i = 0; i < count; i++)
        {
            for (var j = 0; j < count; j++) divisor[j] = (byte)(Times(divisor[j], root) ^ (j + 1 < count ? divisor[j + 1] : 0));
            root = Times(root, 2);
        }
        var rest = new byte[count];
        foreach (var b in data)
        {
            var factor = (byte)(b ^ rest[0]);
            Array.Copy(rest, 1, rest, 0, count - 1);
            rest[^1] = 0;
            for (var i = 0; i < count; i++) rest[i] ^= Times(divisor[i], factor);
        }
        return rest;
    }

    /// <summary>Multiplication in GF(256) modulo x^8 + x^4 + x^3 + x^2 + 1.</summary>
    static byte Times(byte a, byte b)
    {
        var r = 0;
        for (var i = 7; i >= 0; i--) r = r << 1 ^ (r >> 7) * 0x11D ^ (b >> i & 1) * a;
        return (byte)r;
    }

    void Fix(int x, int y, bool dark) { _dark[x, y] = dark; _fixed[x, y] = true; }

    void DrawPatterns()
    {
        for (var i = 0; i < Size; i++) { Fix(6, i, i % 2 == 0); Fix(i, 6, i % 2 == 0); }
        DrawFinder(3, 3);
        DrawFinder(Size - 4, 3);
        DrawFinder(3, Size - 4);
        var places = Alignment[Version - 1];
        foreach (var x in places)
            foreach (var y in places)
            {
                var corner = x == 6 && y == 6 || x == 6 && y == places[^1] || x == places[^1] && y == 6;
                if (corner) continue;
                for (var dy = -2; dy <= 2; dy++) for (var dx = -2; dx <= 2; dx++) Fix(x + dx, y + dy, Math.Max(Math.Abs(dx), Math.Abs(dy)) != 1);
            }
        DrawFormat(0); // keeps its place
        DrawVersion();
    }

    void DrawFinder(int cx, int cy)
    {
        for (var dy = -4; dy <= 4; dy++)
            for (var dx = -4; dx <= 4; dx++)
            {
                int x = cx + dx, y = cy + dy, ring = Math.Max(Math.Abs(dx), Math.Abs(dy));
                if (x >= 0 && x < Size && y >= 0 && y < Size) Fix(x, y, ring is not (2 or 4));
            }
    }

    /// <summary>The error correction level and the mask, twice.</summary>
    void DrawFormat(int mask)
    {
        const int LevelM = 0b00;
        var data = LevelM << 3 | mask;
        var rest = data;
        for (var i = 0; i < 10; i++) rest = rest << 1 ^ (rest >> 9) * 0x537;
        var bits = (data << 10 | rest) ^ 0x5412;
        bool Bit(int i) => (bits >> i & 1) != 0;

        for (var i = 0; i <= 5; i++) Fix(8, i, Bit(i));
        Fix(8, 7, Bit(6));
        Fix(8, 8, Bit(7));
        Fix(7, 8, Bit(8));
        for (var i = 9; i < 15; i++) Fix(14 - i, 8, Bit(i));

        for (var i = 0; i < 8; i++) Fix(Size - 1 - i, 8, Bit(i));
        for (var i = 8; i < 15; i++) Fix(8, Size - 15 + i, Bit(i));
        Fix(8, Size - 8, true);
    }

    void DrawVersion()
    {
        if (Version < 7) return;
        var rest = Version;
        for (var i = 0; i < 12; i++) rest = rest << 1 ^ (rest >> 11) * 0x1F25;
        var bits = Version << 12 | rest;
        for (var i = 0; i < 18; i++)
        {
            int far = Size - 11 + i % 3, near = i / 3;
            var dark = (bits >> i & 1) != 0;
            Fix(far, near, dark);
            Fix(near, far, dark);
        }
    }

    /// <summary>Columns of two from the right, up and down in turn. Column 6 belongs to the timing pattern.</summary>
    void DrawWords(byte[] words)
    {
        var i = 0;
        var up = true;
        for (var right = Size - 1; right >= 1; right -= 2, up = !up)
        {
            if (right == 6) right = 5;
            for (var step = 0; step < Size; step++)
                for (var j = 0; j < 2; j++)
                {
                    int x = right - j, y = up ? Size - 1 - step : step;
                    if (_fixed[x, y] || i >= words.Length * 8) continue;
                    _dark[x, y] = (words[i / 8] >> 7 - i % 8 & 1) != 0;
                    i++;
                }
        }
    }

    void ApplyMask(int mask)
    {
        for (var y = 0; y < Size; y++)
            for (var x = 0; x < Size; x++)
            {
                var flip = mask switch
                {
                    0 => (x + y) % 2 == 0,
                    1 => y % 2 == 0,
                    2 => x % 3 == 0,
                    3 => (x + y) % 3 == 0,
                    4 => (x / 3 + y / 2) % 2 == 0,
                    5 => x * y % 2 + x * y % 3 == 0,
                    6 => (x * y % 2 + x * y % 3) % 2 == 0,
                    _ => ((x + y) % 2 + x * y % 3) % 2 == 0,
                };
                if (flip && !_fixed[x, y]) _dark[x, y] = !_dark[x, y];
            }
    }

    /// <summary>How hard the code would be to read: long runs, blocks, false finders, too much of one colour.</summary>
    int Penalty()
    {
        var p = 0;
        var dark = 0;
        for (var a = 0; a < Size; a++) { p += LinePenalty(i => _dark[i, a]); p += LinePenalty(i => _dark[a, i]); }
        for (var y = 0; y < Size; y++)
            for (var x = 0; x < Size; x++)
            {
                if (_dark[x, y]) dark++;
                if (x > 0 && y > 0 && _dark[x, y] == _dark[x - 1, y] && _dark[x, y] == _dark[x, y - 1] && _dark[x, y] == _dark[x - 1, y - 1]) p += 3;
            }
        var total = Size * Size;
        return p + Math.Abs(dark * 20 - total * 10) / total * 10;
    }

    int LinePenalty(Func<int, bool> at)
    {
        int p = 0, run = 0, last = 0;
        for (var i = 0; i < Size; i++)
        {
            run = i > 0 && at(i) == at(i - 1) ? run + 1 : 1;
            if (run == 5) p += 3; else if (run > 5) p++;
        }
        // 1011101 with four light modules on one side looks like a finder. Outside it is light, too.
        for (var i = 0; i < Size + 4; i++)
        {
            last = (last << 1 | (i < Size && at(i) ? 1 : 0)) & 0x7FF;
            if (last is 0b10111010000 or 0b00001011101) p += 40;
        }
        return p;
    }
}
