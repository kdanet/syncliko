using System.Net;

namespace Syncliko.Network;

/// <summary>A device that announces itself on the local network (Bonjour).</summary>
public sealed record Found(string Instance, IReadOnlyList<IPAddress> Addresses, int Port, IReadOnlyDictionary<string, string> Text)
{
    string? Get(string name) => Text.TryGetValue(name, out var v) ? v : null;
    internal IEnumerable<string> Tags => (Get("t") ?? "").Split(',', StringSplitOptions.RemoveEmptyEntries);
    /// <summary>The device's name while it is open for pairing.</summary>
    internal string? Pairing => Get("p") == "1" ? Get("n") : null;
    internal Key? Key => Syncliko.Network.Key.Parse(Get("k"));
}

/// <summary>What the system needs to know to announce this device. `Text` are the TXT entries.</summary>
public sealed record Announcement(string Instance, int Port, IReadOnlyList<KeyValuePair<string, string>> Text);

/// <summary>Bonjour, which every system does in its own way. The service is <see cref="Protocol.Service"/> in the domain "local".</summary>
public interface IDiscovery : IDisposable
{
    /// <summary>Starts looking. `found` gets the instance name without service and domain, again whenever something about it changes, and may be
    /// called on any thread; our own announcement may be among them. `lost` gets the name of one that has gone.</summary>
    void Browse(Action<Found> found, Action<string> lost);

    /// <summary>Announces this device; a later call replaces the earlier one. Must not block. <see cref="IDisposable.Dispose"/> ends it.</summary>
    void Announce(Announcement a);
}

static class Discovery
{
    /// <summary>A new random name for each start, so nobody can follow the device by it.</summary>
    public static string NewInstance() => Crypto.B64(Crypto.Random(9)).Replace('-', 'x').Replace('_', 'x');

    /// <summary>Only members can tell which network this stands for.</summary>
    public static string Tag(Hash net, string instance) => Crypto.Sha256("tag"u8.ToArray(), net.ToBytes(), System.Text.Encoding.UTF8.GetBytes(instance)).ToString()[..12];
}
