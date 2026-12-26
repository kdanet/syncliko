using Microsoft.Win32;
using Syncliko.Client;

namespace Syncliko.Ui;

/// <summary>The agent among the programs that Windows starts with this user's session.</summary>
sealed class Autostart : IAutostart
{
    const string Run = @"Software\Microsoft\Windows\CurrentVersion\Run";
    /// <summary>Where Task Manager and the Settings app keep their "off". The first byte is odd then.</summary>
    const string Approved = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
    const string Name = "Syncliko";

    static string Command => $"\"{Path.Combine(AppContext.BaseDirectory, Agent.Program)}\" {Agent.Argument}";

    public bool IsOn
    {
        get
        {
            using var run = Registry.CurrentUser.OpenSubKey(Run);
            using var approved = Registry.CurrentUser.OpenSubKey(Approved);
            return run?.GetValue(Name) is string && !(approved?.GetValue(Name) is byte[] { Length: > 0 } b && b[0] % 2 == 1);
        }
    }

    public bool Set(bool on)
    {
        try
        {
            using var run = Registry.CurrentUser.CreateSubKey(Run);
            using var approved = Registry.CurrentUser.OpenSubKey(Approved, writable: true);
            if (on) run.SetValue(Name, Command); else run.DeleteValue(Name, throwOnMissingValue: false);
            approved?.DeleteValue(Name, throwOnMissingValue: false);
            return true;
        }
        catch (Exception e) when (e is UnauthorizedAccessException or System.Security.SecurityException or IOException) { return false; }
    }
}
