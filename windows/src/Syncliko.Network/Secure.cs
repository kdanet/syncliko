using System.Formats.Asn1;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;

namespace Syncliko.Network;

/// <summary>An open connection and who is at the other end.</summary>
sealed record Secured(SslStream Stream, Socket Socket, Key Peer, byte[] Spki) : IDisposable
{
    public void Dispose() { Stream.Dispose(); Socket.Dispose(); }
}

/// <summary>TLS 1.3 with a key of our own on both sides (§1). The key is all that counts: no authorities, names or dates. That the peer holds the
/// key it shows is checked by the system during the handshake.
/// .NET can't choose the key exchange of a connection. The system's order applies: on Windows it begins with X25519, but a Linux device
/// listening picks X25519MLKEM768 or P-384 all the same.</summary>
sealed class Tls(IIdentity identity)
{
    static readonly List<SslApplicationProtocol> Alpn = [new SslApplicationProtocol(Protocol.Alpn)];

    // Offline: a self-signed certificate has no issuer to look for.
    readonly SslStreamCertificateContext _certificate = SslStreamCertificateContext.Create(identity.Certificate, null, offline: true);

    /// <summary>The system builds a chain before it asks us. It must not fetch anything a stranger's certificate points to.</summary>
    static X509ChainPolicy Policy() => new() { TrustMode = X509ChainTrustMode.CustomRootTrust, RevocationMode = X509RevocationMode.NoCheck, DisableCertificateDownloads = true };

    static RemoteCertificateValidationCallback Check(Key? expected) => (_, certificate, _, _) => certificate is not null && KeyOf(certificate) is var (key, _) && (expected is null || expected == key);

    static (Key, byte[])? KeyOf(X509Certificate certificate)
    {
        try { var spki = Crypto.SpkiOf(certificate.GetRawCertData()); return (Key.OfSpki(spki), spki); }
        catch (AsnContentException) { return null; }
    }

    /// <summary>Any key may finish the handshake. Whether a caller is trusted is decided afterwards, from the statements.</summary>
    public Task<Secured> AcceptAsync(Socket socket, CancellationToken stop) => Secure(socket, TimeSpan.FromSeconds(10), stop, (s, t) => s.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
    {
        ServerCertificateContext = _certificate, ClientCertificateRequired = true, EnabledSslProtocols = SslProtocols.Tls13, ApplicationProtocols = Alpn,
        AllowRenegotiation = false, CertificateChainPolicy = Policy(), RemoteCertificateValidationCallback = Check(null),
        AllowTlsResume = false, // a resumed session skips the certificate
    }, t));

    /// <param name="expected">Whoever else answers is hung up on. Null: anybody, as found on the network.</param>
    public async Task<Secured> ConnectAsync(string host, int port, Key? expected, CancellationToken stop)
    {
        var socket = new Socket(SocketType.Stream, ProtocolType.Tcp);
        try
        {
            using var time = CancellationTokenSource.CreateLinkedTokenSource(stop);
            time.CancelAfter(TimeSpan.FromSeconds(5));
            await socket.ConnectAsync(host, port, time.Token).ConfigureAwait(false);
        }
        catch { socket.Dispose(); throw; }
        return await Secure(socket, TimeSpan.FromSeconds(8), stop, (s, t) => s.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
        {
            TargetHost = "", // no name in the clear
            ClientCertificateContext = _certificate, EnabledSslProtocols = SslProtocols.Tls13, ApplicationProtocols = Alpn,
            AllowRenegotiation = false, CertificateChainPolicy = Policy(), RemoteCertificateValidationCallback = Check(expected), AllowTlsResume = false,
        }, t)).ConfigureAwait(false);
    }

    static async Task<Secured> Secure(Socket socket, TimeSpan limit, CancellationToken stop, Func<SslStream, CancellationToken, Task> handshake)
    {
        SslStream? stream = null;
        try
        {
            socket.NoDelay = true;
            stream = new SslStream(new NetworkStream(socket, ownsSocket: true));
            using var time = CancellationTokenSource.CreateLinkedTokenSource(stop);
            time.CancelAfter(limit);
            await handshake(stream, time.Token).ConfigureAwait(false);
            // Without ALPN at the other end the system accepts the connection all the same.
            if (stream.SslProtocol != SslProtocols.Tls13 || stream.NegotiatedApplicationProtocol != Alpn[0]) throw new AuthenticationException("not Syncliko");
            var (key, spki) = (stream.RemoteCertificate is { } c ? KeyOf(c) : null) ?? throw new AuthenticationException("no certificate");
            return new Secured(stream, socket, key, spki);
        }
        catch { stream?.Dispose(); socket.Dispose(); throw; }
    }
}
