using System.Text;
using System.Threading.Channels;

namespace Syncliko.Client;

/// <summary>Opens the way to the agent, starting it first if asked to; null if there is none.</summary>
public delegate Task<Stream?> Connect(bool start, CancellationToken cancel);

/// <summary>Talks to the agent: JSON lines, each conversation on a connection of its own.</summary>
public sealed class AgentClient(Connect connect)
{
    /// <summary>A conversation that goes on until one side ends it.</summary>
    public async Task<Conversation> Talk(Request first, bool start = false, CancellationToken cancel = default)
    {
        try
        {
            if (await connect(start, cancel).ConfigureAwait(false) is not { } stream) return new Conversation(new Failed(start ? Texts.AgentDoesNotStart : Texts.AgentStopped, "noService"));
            var c = new Conversation(stream);
            await c.Say(first).ConfigureAwait(false);
            return c;
        }
        catch (Exception e) when (e is IOException or TimeoutException or UnauthorizedAccessException) { return new Conversation(new Failed(e.Message, "noService")); }
    }

    /// <summary>One question, one answer.</summary>
    public async Task<Answer> Ask(Request request)
    {
        await using var c = await Talk(request).ConfigureAwait(false);
        return await c.Next().ConfigureAwait(false) ?? new Failed(Texts.AgentStopped, "noService");
    }
}

public sealed class Conversation : IAsyncDisposable
{
    readonly Stream? _stream;
    readonly Channel<Answer> _answers = Channel.CreateUnbounded<Answer>();

    internal Conversation(Failed only) { _answers.Writer.TryWrite(only); _answers.Writer.Complete(); }

    internal Conversation(Stream stream) { _stream = stream; _ = Read(stream); }

    async Task Read(Stream stream)
    {
        try
        {
            using var reader = new StreamReader(stream, new UTF8Encoding(false), false, 4096, leaveOpen: true);
            while (await reader.ReadLineAsync().ConfigureAwait(false) is { } line) if (Answer.Parse(line) is { } a) _answers.Writer.TryWrite(a);
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException or OperationCanceledException or InvalidOperationException) { } // the end, one way or another
        finally { _answers.Writer.TryComplete(); }
    }

    public async Task Say(Request r)
    {
        if (_stream is null) return;
        try { await _stream.WriteAsync(Encoding.UTF8.GetBytes(r.ToJson() + "\n")).ConfigureAwait(false); await _stream.FlushAsync().ConfigureAwait(false); }
        catch (Exception e) when (e is IOException or ObjectDisposedException or InvalidOperationException) { } // Next() tells
    }

    /// <summary>Null at the end of the conversation.</summary>
    public async Task<Answer?> Next() => await _answers.Reader.WaitToReadAsync().ConfigureAwait(false) && _answers.Reader.TryRead(out var a) ? a : null;

    /// <summary>The agent takes a lost connection as "cancel".</summary>
    public async ValueTask DisposeAsync() { if (_stream is not null) await _stream.DisposeAsync().ConfigureAwait(false); }
}
