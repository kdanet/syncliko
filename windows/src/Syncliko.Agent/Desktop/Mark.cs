using System.Buffers.Binary;

namespace Syncliko.Agent;

/// <summary>The mark of Syncliko for the notification area, drawn instead of loaded: Windows wants another size on every screen, and light and dark ones. The same
/// line as in linux/packaging/icons/io.github.kdanet.Syncliko-symbolic.svg.</summary>
static class Mark
{
    const double Left = 15, Side = 70, HalfWidth = 6.5;

    /// <summary>How far a point is from the line: two straight ends and two half circles.</summary>
    static double Distance(double x, double y)
    {
        // The ends are cut off straight, so beyond them there is nothing.
        var ends = Math.Min(x is >= 50 and <= 66 ? Math.Abs(y - 22) : 99, x is >= 34 and <= 50 ? Math.Abs(y - 78) : 99);
        var top = x <= 50 ? Math.Abs(double.Hypot(x - 50, y - 36) - 14) : 99;
        var bottom = x >= 50 ? Math.Abs(double.Hypot(x - 50, y - 64) - 14) : 99;
        return Math.Min(ends, Math.Min(top, bottom));
    }

    /// <param name="light">Drawn in white, for a dark taskbar.</param>
    public static Pixels Draw(int size, bool light, bool paused)
    {
        const int fine = 8; // samples per pixel and direction
        var p = new Pixels(size, size, new byte[size * size * 4]);
        var step = Side / (size * fine);
        for (var y = 0; y < size; y++)
            for (var x = 0; x < size; x++)
            {
                var inside = 0;
                for (var i = 0; i < fine * fine; i++)
                    if (Distance(Left + (x * fine + i % fine + 0.5) * step, Left + (y * fine + i / fine + 0.5) * step) <= HalfWidth) inside++;
                p.Bgra.AsSpan((y * size + x) * 4, 3).Fill(light ? (byte)255 : (byte)32);
                p.Bgra[(y * size + x) * 4 + 3] = (byte)(inside * (paused ? 102 : 255) / (fine * fine));
            }
        return p;
    }

    /// <summary>In the form of one picture of an .ico file: a bitmap of double height, whose second half is a mask of one bit per pixel. With an alpha channel the mask
    /// counts for nothing, but it has to be there.</summary>
    public static byte[] ToIcon(Pixels p)
    {
        var stride = p.Width * 4;
        var icon = new byte[40 + p.Bgra.Length + (p.Width + 31) / 32 * 4 * p.Height];
        void Put(int at, int value) => BinaryPrimitives.WriteInt32LittleEndian(icon.AsSpan(at), value);
        Put(0, 40);
        Put(4, p.Width);
        Put(8, p.Height * 2);
        Put(12, 1 | 32 << 16);
        for (var y = 0; y < p.Height; y++) p.Bgra.AsSpan(y * stride, stride).CopyTo(icon.AsSpan(40 + (p.Height - 1 - y) * stride));
        return icon;
    }
}
