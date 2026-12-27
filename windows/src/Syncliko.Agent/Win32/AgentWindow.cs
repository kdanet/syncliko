using Microsoft.Win32;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.UI.Input.KeyboardAndMouse;
using Windows.Win32.UI.Shell;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Syncliko.Agent;

/// <summary>The icon next to the clock with its menu, and what Windows tells about the session. Not for messages only: such windows don't hear that the taskbar has
/// restarted, that its colour has changed or that Windows shuts down, and nobody could ask them to close.</summary>
sealed unsafe class AgentWindow : MessageWindow
{
    public const string Name = "Syncliko.Agent";
    const uint IconMessage = PInvoke.WM_APP + 2, IconId = 1;
    const nuint Again = 1;
    const int QuickPaste = 1;
    const uint ByKeyboard = PInvoke.NIN_SELECT + 1; // NIN_KEYSELECT

    public Action<bool> OpenWindow { get; init; } = _ => { };
    public Action<bool> Pause { get; init; } = _ => { };
    /// <summary>The keys for quick paste, or, with true, the menu: then the list in the window.</summary>
    public Action<bool> OpenRecent { get; init; } = _ => { };
    public Action<bool> Locked { get; init; } = _ => { };
    /// <summary>Asked to stop.</summary>
    public Action Quit { get; init; } = () => { };
    /// <summary>Windows ends the session. When this returns the program may be gone.</summary>
    public Action End { get; init; } = () => { };

    uint _taskbarCreated;
    HICON _icon;
    bool _paused;
    int _connected, _attempts;

    /// <param name="suffix">Of a second instance with a folder of its own.</param>
    public void Open(string suffix = "") => Open(Name, forMessagesOnly: false, title: Name + suffix);

    public void ShowState(bool paused, int connected) => Post(() =>
    {
        (_paused, _connected) = (paused, connected);
        Show();
    });

    /// <summary>Takes these keys in all programs, instead of those before; empty: none. False if another program has them.</summary>
    public Task<bool> TakeShortcut(string keys)
    {
        var done = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        Post(() =>
        {
            PInvoke.UnregisterHotKey(Window, QuickPaste);
            if (Client.Shortcut.Parse(keys) is not { } s) { done.SetResult(true); return; }
            // Holding them down doesn't repeat them.
            var m = HOT_KEY_MODIFIERS.MOD_NOREPEAT;
            if (s.Modifiers.HasFlag(Client.Modifiers.Ctrl)) m |= HOT_KEY_MODIFIERS.MOD_CONTROL;
            if (s.Modifiers.HasFlag(Client.Modifiers.Alt)) m |= HOT_KEY_MODIFIERS.MOD_ALT;
            if (s.Modifiers.HasFlag(Client.Modifiers.Shift)) m |= HOT_KEY_MODIFIERS.MOD_SHIFT;
            if (s.Modifiers.HasFlag(Client.Modifiers.Win)) m |= HOT_KEY_MODIFIERS.MOD_WIN;
            done.SetResult(PInvoke.RegisterHotKey(Window, QuickPaste, m, s.Key)); // the numbers of letters and digits are their characters
        });
        return done.Task;
    }

    protected override void Opened()
    {
        _taskbarCreated = PInvoke.RegisterWindowMessage("TaskbarCreated");
        PInvoke.WTSRegisterSessionNotification(Window, PInvoke.NOTIFY_FOR_THIS_SESSION);
        Show();
    }

    protected override void Closing()
    {
        var d = Data();
        PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_DELETE, &d);
        PInvoke.DestroyIcon(_icon);
    }

    protected override nint? On(uint message, nuint w, nint l)
    {
        switch (message)
        {
            case IconMessage: Pressed((uint)l & 0xffff, (short)w, (short)(w >> 16)); return 0;
            case PInvoke.WM_HOTKEY: OpenRecent(false); return 0;
            case PInvoke.WM_SETTINGCHANGE when Marshal.PtrToStringUni(l) == "ImmersiveColorSet":
            case PInvoke.WM_DISPLAYCHANGE or PInvoke.WM_DPICHANGED: Show(); return null;
            case PInvoke.WM_WTSSESSION_CHANGE:
                if (w is PInvoke.WTS_SESSION_LOCK or PInvoke.WTS_SESSION_UNLOCK) Locked(w == PInvoke.WTS_SESSION_LOCK);
                return 0;
            case PInvoke.WM_TIMER when w == Again: PInvoke.KillTimer(Window, Again); Show(); return 0;
            case PInvoke.WM_CLOSE: Quit(); return 0;
            case PInvoke.WM_QUERYENDSESSION: return 1;
            case PInvoke.WM_ENDSESSION: if (w != 0) End(); return 0;
        }
        if (message == _taskbarCreated && message != 0) { _attempts = 0; Show(); return 0; }
        return null;
    }

    NOTIFYICONDATAW Data() => new() { cbSize = (uint)sizeof(NOTIFYICONDATAW), hWnd = Window, uID = IconId };

    void Show()
    {
        var old = _icon;
        _icon = Draw();
        var d = Data();
        d.uFlags = NOTIFY_ICON_DATA_FLAGS.NIF_MESSAGE | NOTIFY_ICON_DATA_FLAGS.NIF_ICON | NOTIFY_ICON_DATA_FLAGS.NIF_TIP | NOTIFY_ICON_DATA_FLAGS.NIF_SHOWTIP;
        d.uCallbackMessage = IconMessage;
        d.hIcon = _icon;
        d.szTip = Words.Tip(_paused, _connected);
        if (PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_MODIFY, &d)) _attempts = 0;
        else if (PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_ADD, &d)) // not there yet, or not any more
        {
            _attempts = 0;
            d.uVersion = PInvoke.NOTIFYICON_VERSION_4;
            PInvoke.Shell_NotifyIcon(NOTIFY_ICON_MESSAGE.NIM_SETVERSION, &d);
        }
        // Right after signing in the taskbar may be too busy to answer in time, and then it doesn't ask for the icon later. One that starts only now does.
        else if (++_attempts < 30) PInvoke.SetTimer(Window, Again, 2_000, null);
        if (!old.IsNull) PInvoke.DestroyIcon(old);
    }

    HICON Draw()
    {
        // The window is on the main screen, as is the icon.
        var size = PInvoke.GetSystemMetricsForDpi(SYSTEM_METRICS_INDEX.SM_CXSMICON, PInvoke.GetDpiForWindow(Window));
        if (size <= 0) size = 16;
        var icon = Mark.ToIcon(Mark.Draw(size, light: !IsTaskbarLight(), _paused));
        fixed (byte* p = icon) return PInvoke.CreateIconFromResourceEx(p, (uint)icon.Length, true, 0x00030000, size, size, 0);
    }

    static bool IsTaskbarLight() => Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "SystemUsesLightTheme", 0) is 1;

    void Pressed(uint how, int x, int y)
    {
        if (how is PInvoke.NIN_SELECT or ByKeyboard) OpenWindow(false);
        else if (how == PInvoke.WM_CONTEXTMENU) ShowMenu(x, y);
    }

    void ShowMenu(int x, int y)
    {
        const int open = 1, add = 2, pause = 3, quit = 4, recent = 5;
        var menu = PInvoke.CreatePopupMenu();
        if (menu.IsNull) return;
        void Item(int id, string text, MENU_ITEM_FLAGS flags = 0) { fixed (char* t = text) PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_STRING | flags, (nuint)id, t); }
        Item(open, Words.Open);
        Item(recent, Words.Recent);
        Item(add, Words.AddDevice);
        Item(pause, Words.Pause, _paused ? MENU_ITEM_FLAGS.MF_CHECKED : 0);
        PInvoke.AppendMenu(menu, MENU_ITEM_FLAGS.MF_SEPARATOR, 0, (PCWSTR)null);
        Item(quit, Words.Quit);
        // Otherwise the menu wouldn't close when somebody clicks elsewhere; so says the documentation, the empty message included.
        PInvoke.SetForegroundWindow(Window);
        var chosen = PInvoke.TrackPopupMenuEx(menu, (uint)(TRACK_POPUP_MENU_FLAGS.TPM_RETURNCMD | TRACK_POPUP_MENU_FLAGS.TPM_NONOTIFY | TRACK_POPUP_MENU_FLAGS.TPM_RIGHTBUTTON), x, y, Window, null).Value;
        PInvoke.PostMessage(Window, PInvoke.WM_NULL, default, default);
        PInvoke.DestroyMenu(menu);
        switch (chosen)
        {
            case open: OpenWindow(false); break;
            case add: OpenWindow(true); break;
            case recent: OpenRecent(true); break;
            case pause: Pause(!_paused); break;
            case quit: Quit(); break;
        }
    }

    /// <summary>Asks a running agent to stop, and waits until it has. True if there is none left.</summary>
    public static bool Stop(string suffix = "")
    {
        var window = PInvoke.FindWindow(Name, Name + suffix);
        if (window.IsNull) return true;
        uint id;
        if (PInvoke.GetWindowThreadProcessId(window, &id) == 0) return true;
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById((int)id);
            _ = process.SafeHandle; // from now on the number can't go to another program
            return PInvoke.PostMessage(window, PInvoke.WM_CLOSE, default, default) && process.WaitForExit(5_000);
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException) { return true; } // gone meanwhile
        catch (System.ComponentModel.Win32Exception) { }
        // The installer may run as another user, an administrator, who can ask the window but not watch the process.
        if (!PInvoke.PostMessage(window, PInvoke.WM_CLOSE, default, default)) return false;
        for (var i = 0; i < 50; i++)
        {
            Thread.Sleep(100);
            if (PInvoke.FindWindow(Name, Name + suffix).IsNull) return true;
        }
        return false;
    }
}
