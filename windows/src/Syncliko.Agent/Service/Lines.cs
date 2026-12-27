using System.Text;

namespace Syncliko.Agent;

/// <summary>One side of a conversation: a line in, a line out.</summary>
sealed class Lines(Stream stream) : IAsyncDisposable
{
    readonly StreamReader _reader = new(stream, new UTF8Encoding(false), false, 65_536, leaveOpen: true);
    readonly SemaphoreSlim _turn = new(1);
    Task<string?>? _coming;

    /// <summary>The next line, without taking it: whoever waits for something else at the same time can leave it to the next one who asks.</summary>
    public Task<string?> Coming => _coming ??= Read();

    /// <summary>Null when the other side has gone.</summary>
    public async Task<string?> Next()
    {
        var line = await Coming.ConfigureAwait(false);
        _coming = null;
        return line;
    }

    async Task<string?> Read()
    {
        try
        {
            while (await _reader.ReadLineAsync().ConfigureAwait(false) is { } line) if (!string.IsNullOrWhiteSpace(line)) return line;
            return null;
        }
        catch (Exception e) when (IsEnd(e)) { return null; }
    }

    /// <exception cref="IOException">The other side has gone.</exception>
    public async Task Say(byte[] line)
    {
        await _turn.WaitAsync().ConfigureAwait(false);
        try
        {
            await stream.WriteAsync(line).ConfigureAwait(false);
            await stream.FlushAsync().ConfigureAwait(false);
        }
        catch (Exception e) when (IsEnd(e) && e is not IOException) { throw new IOException(e.Message, e); }
        finally { _turn.Release(); }
    }

    static bool IsEnd(Exception e) => e is IOException or ObjectDisposedException or InvalidOperationException or OperationCanceledException;

    public ValueTask DisposeAsync() => stream.DisposeAsync();
}
