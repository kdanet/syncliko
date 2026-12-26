using System.ComponentModel;
using System.Diagnostics;
using Windows.Win32;

namespace Syncliko.Agent;

/// <summary>Clipboard, icon and notifications of this session, for <see cref="Desktop"/>.</summary>
sealed class WindowsDesktop : IDesktop, IDisposable
{
    readonly ClipboardWindow _clipboard;
    readonly AgentWindow _window;
    readonly Toasts? _toasts;

    /// <summary>Who hears what the user does.</summary>
    public Desktop? Desktop { get; set; }

    /// <param name="quit">Asked to stop.</param>
    /// <param name="end">The session ends. Returns when everything is said.</param>
    public WindowsDesktop(Action quit, Action end)
    {
        _clipboard = new ClipboardWindow(raw => Desktop?.Copied(raw));
        _window = new AgentWindow { OpenWindow = OpenWindow, Pause = on => Desktop?.Pause(on), Locked = _clipboard.SetLocked, Quit = quit, End = end };
        _window.Open(WindowsMachine.Suffix);
        try { _toasts = new Toasts((id, key) => Desktop?.Pressed(id, key)); }
        // Switched off by an administrator, for example. The clipboard works without.
        catch (Exception e) { Console.Error.WriteLine($"syncliko: no notifications: {e.Message}"); }
    }

    public void Put(Put p) => _clipboard.Put(p);
    public void ShowState(bool paused, int connected) => _window.ShowState(paused, connected);

    public void Show(Note n)
    {
        try { _toasts?.Show(n); }
        catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
    }

    public void OpenWindow(bool add)
    {
        PInvoke.AllowSetForegroundWindow(uint.MaxValue); // the window comes forward; the click was ours
        Start(new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "SynclikoWindow.exe"), add ? ["add"] : []));
    }

    /// <summary>A name can't contain a quote on Windows, so it stays one argument whatever the other device has called it.</summary>
    public void ShowInFolder(string path) => Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\""));

    public void OpenPage(Uri page) => Start(new ProcessStartInfo(page.AbsoluteUri) { UseShellExecute = true });

    static void Start(ProcessStartInfo p)
    {
        try { using var _ = Process.Start(p); }
        catch (Win32Exception e) { Console.Error.WriteLine($"syncliko: {p.FileName}: {e.Message}"); }
    }

    public void Dispose()
    {
        _toasts?.Dispose();
        _window.Dispose();
        _clipboard.Dispose();
    }
}
