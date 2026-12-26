using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace Syncliko.Ui;

/// <summary>One window per session: a second start brings the first one forward and ends.</summary>
static partial class Program
{
    const int AnyProcess = -1;

    /// <param name="arguments">`add`: at the page for a new device. The icon next to the clock starts it so.</param>
    [STAThread]
    static void Main(string[] arguments)
    {
        var isAdd = arguments is ["add"];
        using var alive = new Mutex(false, @"Local\Syncliko.Window", out var first);
        using var show = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\Syncliko.Window.Show");
        using var add = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\Syncliko.Window.Add");
        if (!first)
        {
            AllowSetForegroundWindow(AnyProcess); // only we may come forward now, and hand that on
            (isAdd ? add : show).Set();
            return;
        }
        SetCurrentProcessExplicitAppUserModelID(Agent.UserModelId);
        WinRT.ComWrappersSupport.InitializeComWrappers();
        Application.Start(start =>
        {
            SynchronizationContext.SetSynchronizationContext(new DispatcherQueueSynchronizationContext(DispatcherQueue.GetForCurrentThread()));
            new App(show, add, isAdd);
        });
    }

    [LibraryImport("shell32.dll", StringMarshalling = StringMarshalling.Utf16)]
    private static partial int SetCurrentProcessExplicitAppUserModelID(string id);

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool AllowSetForegroundWindow(int process);
}
