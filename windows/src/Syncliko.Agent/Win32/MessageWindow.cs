using System.Collections.Concurrent;
using System.ComponentModel;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Syncliko.Agent;

/// <summary>A window nobody sees, on a thread of its own. Windows tells programs what happens by messages to a window.</summary>
abstract unsafe class MessageWindow : IDisposable
{
    const uint Call = PInvoke.WM_APP + 1;

    /// <summary>One window per thread, so the thread knows whose message it is.</summary>
    [ThreadStatic] static MessageWindow? t_this;

    readonly ConcurrentQueue<Action> _calls = [];
    Thread? _thread;
    protected HWND Window { get; private set; }

    /// <param name="forMessagesOnly">Nobody finds it, and it gets no broadcasts.</param>
    protected void Open(string name, bool forMessagesOnly, string? title = null)
    {
        var opened = new TaskCompletionSource();
        _thread = new Thread(() => Run(name, forMessagesOnly, title ?? name, opened)) { IsBackground = true, Name = name };
        _thread.SetApartmentState(ApartmentState.STA);
        _thread.Start();
        opened.Task.GetAwaiter().GetResult();
    }

    /// <summary>The window is there. On its thread, like everything below.</summary>
    protected abstract void Opened();
    protected virtual void Closing() { }
    /// <summary>Null: not our business, Windows does what is usual.</summary>
    protected abstract nint? On(uint message, nuint w, nint l);

    /// <summary>Does something on the window's thread.</summary>
    protected void Post(Action work)
    {
        _calls.Enqueue(work);
        PInvoke.PostMessage(Window, Call, default, default);
    }

    void Run(string name, bool forMessagesOnly, string title, TaskCompletionSource opened)
    {
        t_this = this;
        try
        {
            HINSTANCE program = PInvoke.GetModuleHandle((PCWSTR)null);
            fixed (char* n = name, t = title)
            {
                var c = new WNDCLASSEXW { cbSize = (uint)sizeof(WNDCLASSEXW), lpfnWndProc = &Proc, hInstance = program, lpszClassName = n };
                if (PInvoke.RegisterClassEx(&c) == 0 && Marshal.GetLastPInvokeError() != (int)WIN32_ERROR.ERROR_CLASS_ALREADY_EXISTS) throw new Win32Exception();
                Window = PInvoke.CreateWindowEx(0, n, t, 0, 0, 0, 0, 0, forMessagesOnly ? HWND.HWND_MESSAGE : default, default, program, null);
            }
            if (Window.IsNull) throw new Win32Exception();
            Opened();
        }
        catch (Exception e) { opened.SetException(e); return; }
        opened.SetResult();
        MSG m;
        while (PInvoke.GetMessage(&m, default, 0, 0).Value > 0)
        {
            PInvoke.TranslateMessage(&m);
            PInvoke.DispatchMessage(&m);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    static LRESULT Proc(HWND window, uint message, WPARAM w, LPARAM l)
    {
        // An exception can't pass through Windows; it would end the program.
        if (t_this is { } me && !me.Window.IsNull)
        {
            if (message == Call)
            {
                while (me._calls.TryDequeue(out var work)) Try(work);
                return default;
            }
            if (message == PInvoke.WM_DESTROY)
            {
                Try(me.Closing);
                PInvoke.PostQuitMessage(0);
                return default;
            }
            nint? answer = null;
            Try(() => answer = me.On(message, w, l));
            if (answer is { } a) return (LRESULT)a;
        }
        return PInvoke.DefWindowProc(window, message, w, l);
    }

    static void Try(Action work)
    {
        try { work(); }
        catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
    }

    public void Dispose()
    {
        Post(() => PInvoke.DestroyWindow(Window));
        _thread?.Join(2_000);
    }
}
