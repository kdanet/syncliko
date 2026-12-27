using System.Text;

namespace Syncliko.Agent;

/// <summary>Where a command reads and writes: a terminal, a pipe, or a test.</summary>
sealed class Terminal
{
    public required Stream In { get; init; }
    public required Stream Out { get; init; }
    /// <summary>For people: questions, progress and errors. Standard error, so that pipes stay clean.</summary>
    public required TextWriter Say { get; init; }
    public bool InIsTerminal { get; init; }
    public bool OutIsTerminal { get; init; }
    public bool SayIsTerminal { get; init; }
    /// <summary>What a person types; null: read `In`.</summary>
    public TextReader? Keyboard { get; init; }
    /// <summary>What programs without UTF-8 write into a pipe, `echo` in cmd.exe for one.</summary>
    public Encoding? OldEncoding { get; init; }
    /// <summary>Writes text to the screen; null: UTF-8 to `Out`.</summary>
    public TextWriter? Screen { get; init; }

    TextReader? _lines;

    /// <summary>One reader for all questions: it may have read ahead when the answers come from a script.</summary>
    public async Task<string> ReadLine() => (await (_lines ??= Keyboard ?? new StreamReader(In, new UTF8Encoding(false))).ReadLineAsync().ConfigureAwait(false) ?? "").Trim();

    public Task<string> Ask(string question)
    {
        Say.Write(question);
        Say.Flush();
        return ReadLine();
    }

    public async Task<bool> Confirm(string question) => (await Ask(question + " [y/N] ").ConfigureAwait(false)).ToLowerInvariant() is "y" or "yes" or "д" or "да";

    public void Print(string text)
    {
        if (Screen is not null) { Screen.Write(text); Screen.Flush(); return; }
        Out.Write(Encoding.UTF8.GetBytes(text));
        Out.Flush();
    }

    public void PrintLine(string text) => Print(text + "\n");

    public async Task<byte[]> ReadAll(int most)
    {
        using var all = new MemoryStream();
        var buffer = new byte[65_536];
        while (all.Length < most && await In.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, most - all.Length))).ConfigureAwait(false) is > 0 and var n) all.Write(buffer, 0, n);
        return all.ToArray();
    }

    /// <summary>Text from a pipe as UTF-8. Many Windows programs write UTF-16 or the old code page of the console instead. What isn't text stays as it is.</summary>
    public byte[] Unify(byte[] data)
    {
        if (data.AsSpan().StartsWith((byte[])[0xff, 0xfe])) return Encoding.UTF8.GetBytes(Encoding.Unicode.GetString(data, 2, data.Length - 2));
        if (data.AsSpan().StartsWith((byte[])[0xef, 0xbb, 0xbf])) return data[3..];
        if (OldEncoding is null || data.Contains((byte)0) || Pipes.Utf8(data) is not null) return data;
        return Encoding.UTF8.GetBytes(OldEncoding.GetString(data));
    }
}
