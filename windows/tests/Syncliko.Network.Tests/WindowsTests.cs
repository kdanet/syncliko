using System.Net;
using System.Runtime.Versioning;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using Xunit;

namespace Syncliko.Network.Tests;

/// <summary>What only Windows can show: its key store, and its TLS with a key that stays there.</summary>
public sealed class WindowsFactAttribute : FactAttribute
{
    public WindowsFactAttribute() { if (!OperatingSystem.IsWindows()) Skip = "only on Windows"; }
}

[SupportedOSPlatform("windows")]
public class WindowsTests
{
    [WindowsFact]
    public async Task Two_devices_with_keys_in_the_key_store()
    {
        var names = new[] { "Syncliko test " + Guid.NewGuid(), "Syncliko test " + Guid.NewGuid() };
        var folder = TestDevice.NewFolder();
        try
        {
            using var first = CngIdentity.Open(names[0]);
            using var second = CngIdentity.Open(names[1]);
            using (var again = CngIdentity.Open(names[0])) Assert.Equal(first.Key, again.Key);
            Assert.NotEqual(first.Key, second.Key);
            Assert.True(Crypto.Verify(first.Spki, [1, 2, 3], first.Sign([1, 2, 3])));
            Assert.Equal(first.Spki, Crypto.SpkiOf(first.Certificate.RawData));
            using (var key = first.Certificate.GetECDsaPrivateKey()!) Assert.ThrowsAny<CryptographicException>(() => key.ExportPkcs8PrivateKey());

            Task<Node> Start(string name, IIdentity i) => Node.StartAsync(new NodeOptions { Folder = Path.Combine(folder, name), Received = folder, Name = name, Port = 0, Bind = IPAddress.Loopback }, i);
            await using var a = new TestDevice { Node = await Start("A", first), Events = null!, Folder = TestDevice.NewFolder(), Identity = first, Bind = IPAddress.Loopback };
            await using var b = new TestDevice { Node = await Start("B", second), Events = null!, Folder = TestDevice.NewFolder(), Identity = second, Bind = IPAddress.Loopback };
            (a.Events, b.Events) = (a.Node.Subscribe(), b.Node.Subscribe());
            await TestDevice.Pair(a, b);
            await a.Sees(1); await b.Sees(1);
            await a.Copy("из хранилища ключей");
            await b.Gets("из хранилища ключей");
        }
        finally
        {
            foreach (var n in names) CngIdentity.Delete(n);
            Directory.Delete(folder, recursive: true);
        }
    }
}
