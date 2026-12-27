using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>The devices that Bonjour names, and when each was asked for its details. Windows tells of new names by itself, but not that a device now is open for pairing or
/// has another address, so they are asked again.</summary>
sealed class Instances(Func<long> now)
{
    const string Tail = "." + Protocol.Service + ".local";
    /// <summary>Without an answer for so long it is gone, whether it said goodbye or not: each start of a device has a new name.</summary>
    const long Patience = 3_600_000;
    readonly Dictionary<string, long> _asked = [], _answered = [];

    /// <summary>The name without service and domain; null if it belongs to another service.</summary>
    public static string? NameOf(string full)
    {
        full = full.TrimEnd('.');
        return full.Length > Tail.Length && full.EndsWith(Tail, StringComparison.OrdinalIgnoreCase) ? full[..^Tail.Length] : null;
    }

    public static string FullName(string name) => name + Tail;

    /// <summary>It was announced. True: ask for its details.</summary>
    public bool Seen(string name)
    {
        lock (_asked)
        {
            // The same announcement comes once per network card.
            if (_asked.TryGetValue(name, out var at) && now() - at < 1_000) return false;
            _asked[name] = _answered[name] = now();
            return true;
        }
    }

    /// <summary>It told its details.</summary>
    public void Answered(string name) { lock (_asked) if (_asked.ContainsKey(name)) _answered[name] = now(); }

    /// <summary>It said goodbye. True if it was known.</summary>
    public bool Lost(string name) { lock (_asked) { _answered.Remove(name); return _asked.Remove(name); } }

    /// <summary>Those that haven't answered for an hour; from now on they are unknown.</summary>
    public IReadOnlyList<string> Silent()
    {
        lock (_asked)
        {
            string[] silent = [.. _answered.Where(a => now() - a.Value >= Patience).Select(a => a.Key)];
            foreach (var s in silent) Lost(s);
            return silent;
        }
    }

    /// <summary>Those last asked longer ago than this many ms, now to be asked again.</summary>
    public IReadOnlyList<string> Due(long age)
    {
        lock (_asked)
        {
            string[] due = [.. _asked.Where(a => now() - a.Value >= age).Select(a => a.Key)];
            foreach (var d in due) _asked[d] = now();
            return due;
        }
    }
}
