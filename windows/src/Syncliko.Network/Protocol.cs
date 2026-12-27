namespace Syncliko.Network;

/// <summary>Protocol v2, see docs/network/protocol-draft.md. The reference is linux/crates/protocol and linux/crates/net.</summary>
public static class Protocol
{
    public const int Version = 2;
    public const string Alpn = "syncliko/2";
    public const int DefaultPort = 47833;
    public const string Service = "_syncliko-net._tcp";
    public const int Chunk = 262_144;
    public const int MaxClip = 20 * 1_048_576;

    /// <summary>A copy is delivered while it is younger than this, over all hops together.</summary>
    public const long FreshMs = 120_000;
}
