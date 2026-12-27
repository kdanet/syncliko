using System.Security.Principal;

namespace Syncliko.Agent;

/// <summary>How `syncliko service stop` reaches an agent without a window, one started with --headless or over SSH. It is there for as long as the agent runs.</summary>
static class StopSignal
{
    /// <summary>For all sessions: over SSH one is in another session than at the desk.</summary>
    static string Name { get { using var me = WindowsIdentity.GetCurrent(); return $@"Global\Syncliko-{me.User}{WindowsMachine.Suffix}"; } }

    /// <summary>Null if another program holds the name. Then this one only can't be stopped this way.</summary>
    public static IDisposable? Listen(Action stop)
    {
        try
        {
            var told = new EventWaitHandle(false, EventResetMode.ManualReset, Name, out var isNew);
            if (!isNew) told.Reset(); // whoever stopped the last one still holds it
            ThreadPool.RegisterWaitForSingleObject(told, (_, _) => stop(), null, Timeout.Infinite, executeOnlyOnce: true);
            return told;
        }
        catch (Exception e) when (e is UnauthorizedAccessException or IOException or WaitHandleCannotBeOpenedException) { return null; }
    }

    /// <summary>Asks a running agent to stop, and waits until it has. True if there is none left.</summary>
    public static bool Send()
    {
        try
        {
            for (var i = 0; i < 50; i++)
            {
                if (!EventWaitHandle.TryOpenExisting(Name, out var agent)) return true;
                using (agent) agent.Set();
                Thread.Sleep(100);
            }
        }
        catch (Exception e) when (e is UnauthorizedAccessException or IOException or WaitHandleCannotBeOpenedException) { }
        return false;
    }
}
