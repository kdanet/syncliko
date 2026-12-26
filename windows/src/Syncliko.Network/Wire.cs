using System.Net.Sockets;
using System.Threading.Channels;

namespace Syncliko.Network;

/// <summary>One connection: a task that reads frames, and one that writes them with small messages first, then clips, then files.</summary>
sealed class Wire
{
    /// <summary>A message, a clip whose age is filled in when it's written, or neither: hang up.</summary>
    readonly record struct Out(Message? Message, ClipHeader? Header = null, byte[]? Content = null, long CopiedAt = 0, bool IsReply = false);

    static readonly TimeSpan Stuck = TimeSpan.FromSeconds(30);

    // Who sends a lot and never reads can't fill our memory: beyond these it is cut off. Nothing honest comes near them.
    const int MostReplies = 256, MostWaiting = 16_384;
    /// Messages read, but not handled by the node yet. Beyond this the reader waits, and so in the end does the other side.
    internal const int MostUnhandled = 8;

    readonly Secured _secured;
    readonly Channel<Out> _control = Channel.CreateUnbounded<Out>(new() { SingleReader = true });
    readonly Channel<Message> _clips = Channel.CreateBounded<Message>(new BoundedChannelOptions(2) { SingleReader = true });
    readonly Channel<Message> _files = Channel.CreateBounded<Message>(new BoundedChannelOptions(2) { SingleReader = true });
    readonly SemaphoreSlim _room = new(MostUnhandled);
    readonly Func<Message, byte[], bool> _received;
    readonly Action _closed;
    readonly TaskCompletionSource _said = new(TaskCreationOptions.RunContinuationsAsynchronously);
    long _heard = Clock.Running();
    int _replies, _waiting;

    /// <param name="received">Gets each message with its header as sent and calls <see cref="Handled"/> when done with it. False: nobody listens
    /// any more. Pings are answered here.</param>
    /// <param name="closed">Called once or twice when the connection is over, whoever ended it.</param>
    public Wire(Secured secured, Func<Message, byte[], bool> received, Action closed)
    {
        (_secured, _received, _closed) = (secured, received, closed);
    }

    /// <summary>Separate from the constructor, so that whoever gets the messages knows this connection by then.</summary>
    public void Start()
    {
        var reading = Task.Run(Read);
        _ = Task.Run(() => Write(reading));
    }

    /// <summary>When something last came from the other side.</summary>
    public long Heard => Volatile.Read(ref _heard);

    /// <summary>Done when everything before <see cref="Close"/> is out.</summary>
    public Task Said => _said.Task;

    // These two wait while the connection is busy, and throw ChannelClosedException when it's over.
    public ChannelWriter<Message> Clips => _clips.Writer;
    public ChannelWriter<Message> Files => _files.Writer;

    public void Send(Message m) => Put(new Out(m));
    public void SendClip(ClipHeader h, byte[] content, long copiedAt) => Put(new Out(null, h, content, copiedAt));

    void Put(Out o)
    {
        // Without its socket the connection ends by itself.
        if (Interlocked.Increment(ref _waiting) > MostWaiting) _secured.Socket.Dispose();
        else _control.Writer.TryWrite(o);
    }

    /// An answer of the reader itself. False: too many wait already.
    bool Reply(Message m)
    {
        if (Interlocked.Increment(ref _replies) > MostReplies) return false;
        Put(new Out(m, IsReply: true));
        return true;
    }

    /// <summary>The node is done with one message.</summary>
    public void Handled() => _room.Release();

    /// <summary>Hangs up after what was sent before.</summary>
    public void Close() { _control.Writer.TryWrite(default); _control.Writer.TryComplete(); }

    async Task Read()
    {
        try
        {
            var prefix = new byte[Frame.Prefix];
            while (true)
            {
                await _secured.Stream.ReadExactlyAsync(prefix).ConfigureAwait(false);
                if (Frame.Lengths(prefix) is not var (h, p)) return;
                var header = new byte[h];
                await _secured.Stream.ReadExactlyAsync(header).ConfigureAwait(false);
                Volatile.Write(ref _heard, Clock.Running());
                // Grows as data arrives: the length is only a claim.
                var payload = Array.Empty<byte>();
                for (var at = 0; at < p;)
                {
                    if (at == payload.Length) Array.Resize(ref payload, Math.Min(p, Math.Max(64 * 1024, 2 * at)));
                    var n = await _secured.Stream.ReadAsync(payload.AsMemory(at)).ConfigureAwait(false);
                    if (n == 0) return;
                    at += n;
                    Volatile.Write(ref _heard, Clock.Running());
                }
                Message m;
                try { m = Message.Decode(new Frame(prefix[0], header, payload)); }
                catch (BadFrameException e)
                {
                    if (Reply(Message.Error(e.Code, e.Message))) continue;
                    return;
                }
                if (m is Ping ping)
                {
                    if (Reply(new Pong { T = ping.T })) continue;
                    return;
                }
                await _room.WaitAsync().ConfigureAwait(false);
                if (!_received(m, header)) return;
            }
        }
        catch (Exception e) when (IsBroken(e)) { }
        finally { _closed(); }
    }

    async Task Write(Task reading)
    {
        try
        {
            // One wait per queue, renewed when it's over.
            Task<bool>? control = null, clips = null, files = null;
            while (true)
            {
                Message m;
                if (_control.Reader.TryRead(out var o))
                {
                    Interlocked.Decrement(ref _waiting);
                    if (o.IsReply) Interlocked.Decrement(ref _replies);
                    if (o.Message is not null) m = o.Message;
                    else if (o.Header is null) break;
                    else m = new ClipMessage(o.Header with { Age = (ulong)Math.Max(Clock.Running() - o.CopiedAt, 0) }) { Payload = o.Content!.Length <= Protocol.Chunk ? o.Content : default };
                }
                else if (_clips.Reader.TryRead(out var c)) m = c;
                else if (_files.Reader.TryRead(out var f)) m = f;
                else
                {
                    if (control is null or { IsCompleted: true }) control = _control.Reader.WaitToReadAsync().AsTask();
                    if (clips is null or { IsCompleted: true }) clips = _clips.Reader.WaitToReadAsync().AsTask();
                    if (files is null or { IsCompleted: true }) files = _files.Reader.WaitToReadAsync().AsTask();
                    await Task.WhenAny(control, clips, files).ConfigureAwait(false);
                    continue;
                }
                using var time = new CancellationTokenSource(Stuck);
                await _secured.Stream.WriteAsync(m.Encode().Encode(), time.Token).ConfigureAwait(false);
            }
            // The last words matter ("you are out"). A connection closed while something unread waits is reset, and they would be lost with
            // it, so the other side gets a moment to hang up, too.
            await _secured.Stream.ShutdownAsync().WaitAsync(TimeSpan.FromSeconds(1)).ConfigureAwait(false);
            _secured.Socket.Shutdown(SocketShutdown.Send);
            _said.TrySetResult();
            using var moment = new CancellationTokenSource(TimeSpan.FromSeconds(2));
            await reading.WaitAsync(moment.Token).ConfigureAwait(false);
            // On Windows TLS reads nothing any more once we have said goodbye, so what still comes is taken from the socket itself.
            var rest = new byte[16 * 1024];
            while (await _secured.Socket.ReceiveAsync(rest, SocketFlags.None, moment.Token).ConfigureAwait(false) > 0) { }
        }
        catch (Exception e) when (IsBroken(e)) { }
        finally
        {
            _control.Writer.TryComplete();
            _clips.Writer.TryComplete();
            _files.Writer.TryComplete();
            _said.TrySetResult();
            _secured.Dispose();
            _closed();
        }
    }

    static bool IsBroken(Exception e) =>
        e is IOException or SocketException or ObjectDisposedException or OperationCanceledException or TimeoutException or InvalidOperationException or System.Security.Authentication.AuthenticationException;
}
