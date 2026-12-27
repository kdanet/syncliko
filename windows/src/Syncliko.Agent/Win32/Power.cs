using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.System.Power;
using Windows.Win32.UI.WindowsAndMessaging;

namespace Syncliko.Agent;

/// <summary>Going to sleep and waking up. Needs no window, so it works without a desktop, too.</summary>
static unsafe class Power
{
    static Action? s_sleeps, s_wakes;

    /// <param name="sleeps">Windows waits for it, though not for long.</param>
    public static void Watch(Action sleeps, Action wakes)
    {
        (s_sleeps, s_wakes) = (sleeps, wakes);
        // For as long as the program runs, so it is never freed.
        var how = (DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS*)NativeMemory.AllocZeroed((nuint)sizeof(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS));
        how->Callback = &On;
        void* registration;
        var error = PInvoke.PowerRegisterSuspendResumeNotification(REGISTER_NOTIFICATION_FLAGS.DEVICE_NOTIFY_CALLBACK, (HANDLE)(nint)how, &registration);
        // The node notices sleep by its clock as well, only later.
        if (error != WIN32_ERROR.ERROR_SUCCESS) Console.Error.WriteLine($"syncliko: Windows won't tell about sleep ({(uint)error})");
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvStdcall)])]
    static uint On(void* context, uint what, void* setting)
    {
        try
        {
            if (what == PInvoke.PBT_APMSUSPEND) s_sleeps?.Invoke();
            else if (what == PInvoke.PBT_APMRESUMEAUTOMATIC) s_wakes?.Invoke(); // comes after every sleep, whether anybody is there or not
        }
        catch (Exception e) { Console.Error.WriteLine($"syncliko: {e.Message}"); }
        return 0;
    }
}
