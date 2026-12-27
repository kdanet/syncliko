using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Syncliko.Ui;

/// <summary>One window per session: a second start brings the first one forward and ends.</summary>
static partial class Program
{
    const int AnyProcess = -1;

    /// <param name="arguments">`add`: at the page for a new device, `clips`: at Recent. The icon next to the clock starts it so. `recent`: the panel of quick paste, without the window.</param>
    [STAThread]
    static void Main(string[] arguments)
    {
        var what = arguments is [("add" or "clips" or "recent") and var a] ? a : "show";
        using var alive = new Mutex(false, @"Local\Syncliko.Window", out var first);
        // The agent looks for the last one, see WindowsDesktop.cs.
        var told = new[] { "show", "add", "clips", "recent" }.ToDictionary(w => w, w => new EventWaitHandle(false, EventResetMode.AutoReset, $@"Local\Syncliko.Window.{char.ToUpperInvariant(w[0])}{w[1..]}"));
        if (!first)
        {
            AllowSetForegroundWindow(AnyProcess); // only we may come forward now, and hand that on
            told[what].Set();
            return;
        }
        SetCurrentProcessExplicitAppUserModelID(Agent.UserModelId);
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(start =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            new App(told, what);
        });
    }

    [LibraryImport("shell32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int SetCurrentProcessExplicitAppUserModelID(string id);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AllowSetForegroundWindow(int process);
}
