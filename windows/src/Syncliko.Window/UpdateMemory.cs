using System.Globalization;
using Microsoft.Win32;

namespace Syncliko.Client;

/// <summary>In the registry of this user, where window and agent both find it.</summary>
sealed class UpdateMemory : IUpdateMemory
{
    const string Key = @"Software\Syncliko";

    static object? Get(string name)
    {
        try { using var k = Registry.CurrentUser.OpenSubKey(Key); return k?.GetValue(name); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { return null; }
    }

    static void Set(string name, object? value)
    {
        try
        {
            using var k = Registry.CurrentUser.CreateSubKey(Key);
            if (value is null) k.DeleteValue(name, throwOnMissingValue: false); else k.SetValue(name, value);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { } // then it's asked again
    }

    public bool Automatic { get => Get("CheckForUpdates") is not 0; set => Set("CheckForUpdates", value ? 1 : 0); }
    public string? Available { get => Get("AvailableUpdate") as string; set => Set("AvailableUpdate", value); }
    public string? Told { get => Get("ToldAboutUpdate") as string; set => Set("ToldAboutUpdate", value); }
    public DateTimeOffset? Checked
    {
        get => DateTimeOffset.TryParse(Get("LastUpdateCheck") as string, CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var t) ? t : null;
        set => Set("LastUpdateCheck", value?.ToString("o", CultureInfo.InvariantCulture));
    }
}
