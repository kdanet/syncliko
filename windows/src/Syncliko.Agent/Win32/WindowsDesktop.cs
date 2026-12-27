using System.ComponentModel;
using System.Diagnostics;
using Syncliko.Network;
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
        _clipboard = new ClipboardWindow((raw, copy, change) => Desktop?.Copied(raw, copy, change), () => Desktop?.Copying() ?? new LocalCopy(), copy => Desktop?.Failed(copy));
        _window = new AgentWindow { OpenWindow = OpenWindow, OpenRecent = OpenRecent, Pause = on => Desktop?.Pause(on), Locked = _clipboard.SetLocked, Quit = quit, End = end };
        _window.Open(WindowsMachine.Suffix);
        try { _toasts = new Toasts((id, key) => Desktop?.Pressed(id, key)); }
        // Switched off by an administrator, for example. The clipboard works without.
        catch (Exception e) { Console.Error.WriteLine($"syncliko: no notifications: {e.Message}"); }
    }

    public void Put(Put p) => _clipboard.Put(p);
    public long Changes => _clipboard.Changes;
    public void Judge(long change, bool isCopy) => _clipboard.Judge(change, isCopy);
    public Task<bool> Paste() => Task.Run(Pasting.Paste);
    /// <summary>A second instance leaves them to the first one.</summary>
    public Task<bool> TakeShortcut(string keys) => _window.TakeShortcut(WindowsMachine.Suffix.Length == 0 ? keys : "");
    public void ShowState(bool paused, int connected) => _window.ShowState(paused, connected);

    public void Show(Note n)
    {
        try { _toasts?.Show(n); }
        catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
    }

    public void OpenWindow(bool add)
    {
        PInvoke.AllowSetForegroundWindow(uint.MaxValue); // the window comes forward; the click was ours
        StartWindow(add ? ["add"] : []);
    }

    /// <summary>The panel over the program the user works in, or, with `list`, the page in the window.</summary>
    void OpenRecent(bool list)
    {
        PInvoke.AllowSetForegroundWindow(uint.MaxValue);
        // The program of the window stays for a while after the panel was open: then it takes no time.
        if (!list && EventWaitHandle.TryOpenExisting(@"Local\Syncliko.Window.Recent", out var open)) { using (open) open.Set(); return; }
        StartWindow(list ? "clips" : "recent");
    }

    static void StartWindow(params string[] arguments) => Start(new ProcessStartInfo(Path.Combine(AppContext.BaseDirectory, "SynclikoWindow.exe"), arguments));

    /// <summary>With its full path: Windows would look for it next to us first.</summary>
    static string Explorer => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");

    /// <summary>A name can't contain a quote on Windows, so it stays one argument whatever the other device has called it.</summary>
    public void ShowInFolder(string path) => Start(new ProcessStartInfo(Explorer, $"/select,\"{path}\""));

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
