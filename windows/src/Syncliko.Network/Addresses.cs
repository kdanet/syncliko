using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;

namespace Syncliko.Network;

static class Addresses
{
    // Bridges that containers and virtual machines make: they repeat on every machine. A Hyper-V switch to the real network ("vEthernet
    // (External…)") isn't among them, since it takes over the address of the network card.
    static readonly string[] Virtual =
        ["docker", "br-", "virbr", "veth", "lxc", "lxd", "podman", "cni", "flannel", "vmnet", "bridge", "vEthernet (Default Switch)", "vEthernet (WSL", "vEthernet (nat)",
         "VirtualBox Host-Only", "VMware Network Adapter VMnet"];

    static bool IsVirtual(string name) => Virtual.Any(v => name.StartsWith(v, StringComparison.Ordinal));

    static IPAddress Plain(IPAddress ip) => ip.IsIPv4MappedToIPv6 ? ip.MapToIPv4() : ip;

    /// <summary>Tailscale and the like: 100.64.0.0/10 and fc00::/7.</summary>
    public static bool IsOverlay(IPAddress address)
    {
        var ip = Plain(address);
        var b = ip.GetAddressBytes();
        return ip.AddressFamily == AddressFamily.InterNetwork ? b[0] == 100 && (b[1] & 0xc0) == 64 : (b[0] & 0xfe) == 0xfc;
    }

    /// <summary>Their scope means nothing elsewhere.</summary>
    public static bool IsLinkLocal(IPAddress address)
    {
        var ip = Plain(address);
        return ip.AddressFamily == AddressFamily.InterNetwork ? ip.GetAddressBytes() is [169, 254, ..] : ip.IsIPv6LinkLocal;
    }

    /// <summary>An address or a name, as others tell us. Anything else would only end up in our own messages.</summary>
    public static bool IsHost(string text) => text.Length is > 0 and < 256 && text.All(c => char.IsAsciiLetterOrDigit(c) || c is '.' or ':' or '-' or '_' or '%');

    public static Endpoint At(IPAddress address, int port) => new() { Host = Plain(address).ToString(), Kind = IsOverlay(address) ? "overlay" : "lan", Port = (ushort)port };

    /// <summary>Where other devices may reach this one, the addresses of the local network first.</summary>
    public static List<IPAddress> Mine()
    {
        try
        {
            return NetworkInterface.GetAllNetworkInterfaces()
                .Where(i => i.OperationalStatus is OperationalStatus.Up or OperationalStatus.Unknown && i.NetworkInterfaceType != NetworkInterfaceType.Loopback && !IsVirtual(i.Name) && !IsVirtual(i.Description))
                .SelectMany(i => i.GetIPProperties().UnicastAddresses).Select(a => a.Address)
                .Where(a => a.AddressFamily is AddressFamily.InterNetwork or AddressFamily.InterNetworkV6 && !IPAddress.IsLoopback(a) && !IsLinkLocal(a))
                .OrderBy(IsOverlay).ThenBy(a => a.AddressFamily == AddressFamily.InterNetworkV6).Distinct().ToList();
        }
        catch (NetworkInformationException) { return []; }
    }
}
