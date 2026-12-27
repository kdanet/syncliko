using System.Text;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Console;

namespace Syncliko.Agent;

/// <summary>syncliko.exe is a console program, so shells wait for it, pipes work, and it prints where it was started. The other way round, a program for the
/// desktop that attaches itself to the console of its parent, the shell wouldn't wait and both would write over each other.
/// The price: started without a console, by Windows at sign-in for one, such a program gets a new one, with a window. The manifest forbids that
/// (consoleAllocationPolicy, Windows 11 24H2 and later); older ones show it for a moment, until <see cref="LetGo"/>.</summary>
static unsafe class WindowsConsole
{
    /// <summary>For the service: closes a console that was made just for us. One of a shell stays.</summary>
    public static void LetGo()
    {
        var others = stackalloc uint[2];
        if (PInvoke.GetConsoleProcessList(others, 2) != 1) return;
        // These handles end with the console, but their numbers stay, and the next file or socket may get one of them. Then our messages would go in there.
        CONSOLE_MODE mode;
        foreach (var which in Standard) if (PInvoke.GetConsoleMode(PInvoke.GetStdHandle(which), &mode)) PInvoke.SetStdHandle(which, HANDLE.Null);
        PInvoke.FreeConsole();
    }

    static ReadOnlySpan<STD_HANDLE> Standard => [STD_HANDLE.STD_INPUT_HANDLE, STD_HANDLE.STD_OUTPUT_HANDLE, STD_HANDLE.STD_ERROR_HANDLE];

    /// <summary>Before starting what outlives us. Otherwise it gets our standard output, too, and whoever reads that through a pipe waits for its end for ever.</summary>
    public static void KeepHandles() { foreach (var which in Standard) PInvoke.SetHandleInformation(PInvoke.GetStdHandle(which), (uint)HANDLE_FLAGS.HANDLE_FLAG_INHERIT, 0); }

    public static Terminal Open()
    {
        bool inIs = !Console.IsInputRedirected, outIs = !Console.IsOutputRedirected, sayIs = !Console.IsErrorRedirected;
        // UTF-16 is what the console itself uses: every character works, and the code page of the shell stays as it is.
        if (outIs || sayIs) Console.OutputEncoding = Encoding.Unicode;
        if (inIs) Console.InputEncoding = Encoding.Unicode;
        if (sayIs) AllowColours(STD_HANDLE.STD_ERROR_HANDLE);
        return new Terminal
        {
            In = Console.OpenStandardInput(), Out = Console.OpenStandardOutput(),
            Say = sayIs ? Console.Error : new StreamWriter(Console.OpenStandardError(), new UTF8Encoding(false)) { AutoFlush = true },
            InIsTerminal = inIs, OutIsTerminal = outIs, SayIsTerminal = sayIs,
            Keyboard = inIs ? Console.In : null, Screen = outIs ? Console.Out : null,
            OldEncoding = OldEncoding(),
        };
    }

    /// <summary>The code page of the console, 866 for a Russian one: `echo` in cmd.exe writes that into a pipe.</summary>
    static Encoding? OldEncoding()
    {
        var page = (int)PInvoke.GetConsoleCP();
        try { return page is 0 or 65001 ? null : CodePagesEncodingProvider.Instance.GetEncoding(page); }
        catch (Exception e) when (e is ArgumentException or NotSupportedException) { return null; }
    }

    /// <summary>The QR code sets its colours by escape sequences.</summary>
    static void AllowColours(STD_HANDLE which)
    {
        var handle = PInvoke.GetStdHandle(which);
        CONSOLE_MODE mode;
        if (PInvoke.GetConsoleMode(handle, &mode)) PInvoke.SetConsoleMode(handle, mode | CONSOLE_MODE.ENABLE_VIRTUAL_TERMINAL_PROCESSING);
    }
}
