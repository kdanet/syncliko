using Microsoft.Win32;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.Marshalling;
using Windows.Data.Xml.Dom;
using Windows.UI.Notifications;
using Windows.Win32;
using Windows.Win32.System.Com;

namespace Syncliko.Agent;

/// <summary>Notifications. Windows shows them for a program that isn't a package if the registry says who it is, and reports clicks to a COM class that is named there, too.
/// So it works without the Windows App SDK, also for a click in the notification centre hours later. If the agent doesn't run then, Windows starts it.</summary>
sealed unsafe class Toasts : IDisposable
{
    /// <summary>Not the id of the window: its shortcut in the start menu would be asked for the COM class instead of the registry.</summary>
    const string Id = "io.github.kdanet.Syncliko.Agent";
    internal static readonly Guid Class = new("5d8f7b52-3c1e-4b7a-9d0c-1f6e2a94c7b3");
    static readonly StrategyBasedComWrappers Wrappers = new();

    readonly ToastNotifier _notifier;
    readonly uint _registration;
    readonly Action<string, string> _pressed;
    /// <summary>The last ones: their events end with the object.</summary>
    readonly Queue<ToastNotification> _shown = [];

    /// <param name="pressed">Id of the notification and key of the button, on any thread.</param>
    /// <exception cref="Exception">Windows doesn't let us.</exception>
    public Toasts(Action<string, string> pressed)
    {
        _pressed = pressed;
        Register();
        _notifier = ToastNotificationManager.CreateToastNotifier(Id);
        // The buttons of the last run lead nowhere now.
        try { ToastNotificationManager.History.Clear(Id); } catch (Exception) { } // it may never have shown any
        _registration = Listen(pressed);
    }

    /// <summary>Hands Windows the class it calls for a click.</summary>
    internal static uint Listen(Action<string, string> pressed)
    {
        var factory = Wrappers.GetOrCreateComInterfaceForObject(new Factory(new Activated(pressed)), CreateComInterfaceFlags.None);
        try
        {
            PInvoke.CoRegisterClassObject(Class, (IUnknown*)factory, CLSCTX.CLSCTX_LOCAL_SERVER, REGCLS.REGCLS_MULTIPLEUSE, out var registration).ThrowOnFailure();
            return registration;
        }
        finally { Marshal.Release(factory); }
    }

    static void Register()
    {
        const string classes = @"HKEY_CURRENT_USER\Software\Classes\";
        Registry.SetValue($@"{classes}CLSID\{Class:B}\LocalServer32", "", $"\"{Environment.ProcessPath}\" run");
        var app = $@"{classes}AppUserModelId\{Id}";
        Registry.SetValue(app, "DisplayName", "Syncliko");
        Registry.SetValue(app, "CustomActivator", Class.ToString("B"));
        var icon = Path.Combine(AppContext.BaseDirectory, "Assets", "Syncliko.png");
        if (File.Exists(icon)) Registry.SetValue(app, "IconUri", icon);
    }

    public void Show(Note n)
    {
        var xml = new XmlDocument();
        xml.LoadXml(Toast.Xml(n));
        // What was offered or asked hours ago is of no use any more.
        var toast = new ToastNotification(xml) { Tag = n.Id, ExpirationTime = DateTimeOffset.Now.AddHours(n.Buttons.Count > 0 ? 1 : 24) };
        // One that only went to the notification centre can still be answered there.
        toast.Dismissed += (_, e) => { if (e.Reason == ToastDismissalReason.UserCanceled) _pressed(n.Id, Toast.Dismissed); };
        lock (_shown)
        {
            _shown.Enqueue(toast);
            if (_shown.Count > 64) _shown.Dequeue();
        }
        _notifier.Show(toast);
    }

    public void Dispose() => PInvoke.CoRevokeClassObject(_registration);
}

[GeneratedComInterface, Guid("53e31837-6600-4a81-9395-75cffe746f94")]
partial interface INotificationActivationCallback
{
    void Activate([MarshalAs(UnmanagedType.LPWStr)] string? app, [MarshalAs(UnmanagedType.LPWStr)] string? arguments, nint inputs, uint count);
}

[GeneratedComInterface, Guid("00000001-0000-0000-c000-000000000046")]
partial interface IClassFactory
{
    [PreserveSig] int CreateInstance(nint outer, in Guid wanted, out nint made);
    [PreserveSig] int LockServer(int isLocked);
}

[GeneratedComClass]
sealed partial class Activated(Action<string, string> pressed) : INotificationActivationCallback
{
    public void Activate(string? app, string? arguments, nint inputs, uint count) { if (Toast.Parse(arguments) is var (id, key)) pressed(id, key); }
}

[GeneratedComClass]
sealed partial class Factory(Activated one) : IClassFactory
{
    static readonly StrategyBasedComWrappers Wrappers = new();

    public int CreateInstance(nint outer, in Guid wanted, out nint made)
    {
        made = 0;
        if (outer != 0) return unchecked((int)0x80040110); // CLASS_E_NOAGGREGATION
        var unknown = Wrappers.GetOrCreateComInterfaceForObject(one, CreateComInterfaceFlags.None);
        try { return Marshal.QueryInterface(unknown, wanted, out made); }
        finally { Marshal.Release(unknown); }
    }

    public int LockServer(int isLocked) => 0;
}
