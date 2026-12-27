using System.Diagnostics;
using System.Runtime.InteropServices;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.Win32;
using Syncliko.Client;
using Windows.Graphics;

namespace Syncliko.Ui;

/// <summary>Quick paste: recent clips over the program the user works in. After the first time the window only hides, so that it opens at once.</summary>
public sealed partial class RecentWindow : Window, IPanel
{
    /// <summary>In effective pixels.</summary>
    const int ListWidth = 600, PreviewWidth = 360, Tall = 500;
    /// <summary>Then it goes for good, unless there is another window. It takes some memory.</summary>
    static readonly TimeSpan Idle = TimeSpan.FromMinutes(30);
    const string Key = @"Software\Syncliko", PreviewName = "QuickPastePreview";

    readonly RecentView _view;
    readonly IntPtr _handle;
    readonly Hold _hold = new();
    readonly DispatcherQueueTimer _look, _idle;
    /// <summary>The program that had the keyboard.</summary>
    IntPtr _before;
    bool _isOpen, _isReady;
    /// <summary>The shortcut pressed again before the list was there.</summary>
    int _early;
    CancellationTokenSource? _following;

    public RecentModel Model { get; }

    /// <param name="over">It hasn't been used for a while.</param>
    internal RecentWindow(Action over)
    {
        Model = new RecentModel(Agent.Connect(), Open, this) { ShowsPreview = Registry.GetValue($@"HKEY_CURRENT_USER\{Key}", PreviewName, 0) is 1 };
        InitializeComponent();
        Title = "Syncliko";
        _handle = WinRT.Interop.WindowNative.GetWindowHandle(this);
        ExtendsContentIntoTitleBar = true;
        var p = OverlappedPresenter.Create();
        p.SetBorderAndTitleBar(true, false);
        (p.IsResizable, p.IsMaximizable, p.IsMinimizable, p.IsAlwaysOnTop) = (false, false, false, true);
        AppWindow.SetPresenter(p);
        AppWindow.IsShownInSwitchers = false;
        Place.Content = _view = new RecentView(Model) { Dismiss = PutAway, Waits = _hold.Enter };
        Model.PropertyChanged += (_, e) => { if (e.PropertyName == nameof(Model.ShowsPreview)) PreviewChanged(); };

        // Looked up rather than told by events: a quick hand lets go before the window has the keyboard.
        _look = Timer(TimeSpan.FromMilliseconds(20), () => { if (_hold.Look(Held())) _ = Model.PickSelected(); if (!_hold.IsOn) _look!.Stop(); });
        _idle = Timer(Idle, over);
        Activated += (_, e) => { if (e.WindowActivationState == WindowActivationState.Deactivated) PutAway(); else if (_isOpen) _view.FocusSearch(); };
        // Alt+F4
        AppWindow.Closing += (_, e) => { if (!_isOpen) return; e.Cancel = true; PutAway(); };
    }

    DispatcherQueueTimer Timer(TimeSpan every, Action act)
    {
        var t = DispatcherQueue.CreateTimer();
        t.Interval = every;
        t.Tick += (_, _) => act();
        return t;
    }

    /// <summary>The shortcut was pressed.</summary>
    internal async void Press()
    {
        if (_isOpen)
        {
            if (!_isReady) _early++;
            else if (_hold.Press()) await Model.Next();
            else PutAway();
            return;
        }
        (_isOpen, _isReady, _early) = (true, false, 0);
        _idle.Stop();
        _before = GetForegroundWindow();
        var ready = Model.Start();
        Arrange();
        AppWindow.Show();
        Activate();
        SetForegroundWindow(_handle);
        _view.FocusSearch();
        // The agent answers within milliseconds. Without it there is nothing to hold for.
        await Task.WhenAny(ready, Task.Delay(1_500));
        if (!_isOpen) return;
        _hold.Open(Model.ShortcutModifiers, Held());
        _isReady = true;
        if (_hold.IsOn) _look.Start();
        for (; _early > 0; _early--) if (_hold.Press()) await Model.Next();
        _following = new CancellationTokenSource();
        _ = Model.Follow(_following.Token);
    }

    void PutAway()
    {
        if (!_isOpen) return;
        _isOpen = false;
        _hold.Cancel();
        _look.Stop();
        _following?.Cancel();
        _following = null;
        AppWindow.Hide();
        _idle.Start();
    }

    void IPanel.Close() => PutAway();

    public async Task GiveBack()
    {
        // While we are in front we may say who is next.
        if (_before != IntPtr.Zero) SetForegroundWindow(_before);
        PutAway();
        for (var t = Stopwatch.StartNew(); t.ElapsedMilliseconds < 400 && GetForegroundWindow() != _before;) await Task.Delay(10);
    }

    // ---- size and place

    /// <summary>On the screen with the pointer: in the middle, a fifth of the way down.</summary>
    void Arrange()
    {
        GetCursorPos(out var pointer);
        var area = DisplayArea.GetFromPoint(new PointInt32((int)pointer, (int)(pointer >> 32)), DisplayAreaFallback.Nearest).WorkArea;
        // Onto that screen first: the scale is the one of the screen where it is.
        AppWindow.Move(new PointInt32(area.X + area.Width / 2, area.Y + area.Height / 5));
        var scale = GetDpiForWindow(_handle) / 96.0;
        var (w, h) = (Math.Min((int)(Wide * scale), area.Width), Math.Min((int)(Tall * scale), area.Height));
        AppWindow.MoveAndResize(new RectInt32(area.X + (area.Width - w) / 2, Math.Min(area.Y + area.Height / 5, area.Y + area.Height - h), w, h));
    }

    int Wide => ListWidth + (Model.ShowsPreview ? PreviewWidth : 0);

    /// <summary>The left side stays where it is, unless the window would leave the screen.</summary>
    void PreviewChanged()
    {
        try { Registry.SetValue($@"HKEY_CURRENT_USER\{Key}", PreviewName, Model.ShowsPreview ? 1 : 0); } catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        if (!_isOpen) return;
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Nearest).WorkArea;
        var w = Math.Min((int)(Wide * GetDpiForWindow(_handle) / 96.0), area.Width);
        AppWindow.MoveAndResize(new RectInt32(Math.Clamp(AppWindow.Position.X, area.X, area.X + area.Width - w), AppWindow.Position.Y, w, AppWindow.Size.Height));
    }

    static void Open(Uri page)
    {
        try { using var _ = Process.Start(new ProcessStartInfo(page.AbsoluteUri) { UseShellExecute = true }); }
        catch (System.ComponentModel.Win32Exception) { } // no browser
    }

    // ---- Windows

    static Modifiers Held()
    {
        static bool Down(int key) => GetAsyncKeyState(key) < 0;
        var m = Modifiers.None;
        if (Down(0x11)) m |= Modifiers.Ctrl;
        if (Down(0x12)) m |= Modifiers.Alt;
        if (Down(0x10)) m |= Modifiers.Shift;
        if (Down(0x5b) || Down(0x5c)) m |= Modifiers.Win;
        return m;
    }

    [LibraryImport("user32.dll")]
    private static partial short GetAsyncKeyState(int key);

    [LibraryImport("user32.dll")]
    private static partial IntPtr GetForegroundWindow();

    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool SetForegroundWindow(IntPtr window);

    /// <param name="point">Two numbers of 32 bits, x in the lower half.</param>
    [LibraryImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static partial bool GetCursorPos(out long point);

    [LibraryImport("user32.dll")]
    private static partial uint GetDpiForWindow(IntPtr window);
}
