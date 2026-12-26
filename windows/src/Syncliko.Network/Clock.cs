using System.Runtime.InteropServices;

namespace Syncliko.Network;

public static partial class Clock
{
    /// <summary>Wall clock in ms.</summary>
    public static long Wall() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();

    /// <summary>ms on a clock that also runs while the device sleeps, or an old copy would look fresh after waking. Neither Stopwatch nor
    /// Environment.TickCount64 promises that on every system and in every version of .NET, so the systems are asked directly.</summary>
    public static long Running()
    {
        long ms;
        if (OperatingSystem.IsWindows()) ms = (long)GetTickCount64();
        else
        {
            // Linux: CLOCK_BOOTTIME. On macOS CLOCK_MONOTONIC runs during sleep.
            if (clock_gettime(OperatingSystem.IsLinux() ? 7 : 6, out var t) != 0) throw new InvalidOperationException("no clock");
            ms = t.Seconds * 1000 + t.Nanoseconds / 1_000_000;
        }
        // Far from zero, so that something older than the last start of the machine has a time, too.
        return (1L << 40) + ms;
    }

    /// <summary>The time of something that is `age` old now, even if the age is nonsense.</summary>
    internal static long Before(long now, ulong age) => age >= (ulong)now ? 0 : now - (long)age;

    [StructLayout(LayoutKind.Sequential)]
    struct Time { public nint Seconds; public nint Nanoseconds; }

    // Counts sleep and hibernation. The step of 10 to 16 ms is fine for everything here.
    [LibraryImport("kernel32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static partial ulong GetTickCount64();

    [LibraryImport("libc")]
    private static partial int clock_gettime(int clock, out Time time);
}
