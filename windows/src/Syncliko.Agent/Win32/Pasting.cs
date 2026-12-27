using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.System.Threading;
using Windows.Win32.UI.Input.KeyboardAndMouse;

namespace Syncliko.Agent;

/// <summary>Pastes in the program the user works in, by pressing the keys for it.</summary>
static unsafe class Pasting
{
    static readonly VIRTUAL_KEY[] Modifiers = [VIRTUAL_KEY.VK_CONTROL, VIRTUAL_KEY.VK_MENU, VIRTUAL_KEY.VK_SHIFT, VIRTUAL_KEY.VK_LWIN, VIRTUAL_KEY.VK_RWIN];

    static bool IsDown(VIRTUAL_KEY k) => PInvoke.GetAsyncKeyState((int)k) < 0;

    /// <summary>False if that program wouldn't get them. Takes a moment, so not on a thread that others wait for.</summary>
    public static bool Paste()
    {
        // Another key that is still down would make something else of Ctrl+V.
        for (var i = 0; Modifiers.Any(IsDown); i++) { if (i > 100) return false; Thread.Sleep(20); }
        var window = PInvoke.GetForegroundWindow();
        if (window.IsNull || !MayPress(window)) return false;
        INPUT[] keys = [Key(VIRTUAL_KEY.VK_CONTROL, false), Key(VIRTUAL_KEY.VK_V, false), Key(VIRTUAL_KEY.VK_V, true), Key(VIRTUAL_KEY.VK_CONTROL, true)];
        fixed (INPUT* k = keys) return PInvoke.SendInput((uint)keys.Length, k, sizeof(INPUT)) == keys.Length;
    }

    static INPUT Key(VIRTUAL_KEY key, bool up)
    {
        var i = new INPUT { type = INPUT_TYPE.INPUT_KEYBOARD };
        i.Anonymous.ki = new KEYBDINPUT { wVk = key, dwFlags = up ? KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP : 0 };
        return i;
    }

    /// <summary>Windows swallows keys for a program that runs as administrator, without a word. And our own window has nothing to paste into.</summary>
    static bool MayPress(HWND window)
    {
        uint id;
        if (PInvoke.GetWindowThreadProcessId(window, &id) == 0) return false;
        try
        {
            using var p = System.Diagnostics.Process.GetProcessById((int)id);
            if (p.ProcessName.Equals("SynclikoWindow", StringComparison.OrdinalIgnoreCase)) return false;
        }
        catch (Exception e) when (e is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception) { return false; }
        if (Environment.IsPrivilegedProcess) return true;
        var process = PInvoke.OpenProcess(PROCESS_ACCESS_RIGHTS.PROCESS_QUERY_LIMITED_INFORMATION, false, id);
        if (process.IsNull) return false;
        HANDLE token;
        try { if (!PInvoke.OpenProcessToken(process, TOKEN_ACCESS_MASK.TOKEN_QUERY, &token)) return false; } // of an administrator
        finally { PInvoke.CloseHandle(process); }
        TOKEN_ELEVATION elevation;
        uint size;
        var known = PInvoke.GetTokenInformation(token, TOKEN_INFORMATION_CLASS.TokenElevation, &elevation, (uint)sizeof(TOKEN_ELEVATION), &size);
        PInvoke.CloseHandle(token);
        return known && elevation.TokenIsElevated == 0;
    }
}
