using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Principal;

namespace Syncliko.Client;

/// <summary>The agent's named pipe.</summary>
/// <param name="name">syncliko-SID of the user</param>
/// <param name="start">starts the agent; false if that is impossible</param>
public sealed class AgentPipe(string name, Func<bool> start, int attempts = 40, int pause = 250)
{
    public async Task<Stream?> Connect(bool mayStart, CancellationToken cancel)
    {
        if (await Try(cancel).ConfigureAwait(false) is { } first) return first;
        if (!mayStart || !start()) return null;
        for (var i = 0; i < attempts; i++)
        {
            await Task.Delay(pause, cancel).ConfigureAwait(false);
            if (await Try(cancel).ConfigureAwait(false) is { } s) return s;
        }
        return null;
    }

    async Task<Stream?> Try(CancellationToken cancel)
    {
        // Identification: the agent may see who asks, but not act for them.
        var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous, TokenImpersonationLevel.Identification);
        try
        {
            await pipe.ConnectAsync(200, cancel).ConfigureAwait(false);
            return IsMine(pipe) ? pipe : throw new UnauthorizedAccessException("another user's program answers instead of Syncliko");
        }
        catch (Exception e) when (e is TimeoutException or IOException) { await pipe.DisposeAsync().ConfigureAwait(false); return null; }
        catch { await pipe.DisposeAsync().ConfigureAwait(false); throw; }
    }

    /// <summary>A pipe of the same name that somebody else has made isn't the agent. Not PipeOptions.CurrentUserOnly: for an administrator without the questions of UAC, as
    /// in Windows Sandbox, .NET expects the group of administrators as the owner, and the agent's pipe belongs to the user.</summary>
    static bool IsMine(NamedPipeClientStream pipe)
    {
        if (!OperatingSystem.IsWindows()) return true; // only in tests
        using var me = WindowsIdentity.GetCurrent();
        return me.User!.Equals(pipe.GetAccessControl().GetOwner(typeof(SecurityIdentifier)));
    }

    /// <summary>Starts a program from the folder of this one, without a console window.</summary>
    public static bool StartBeside(string program, params string[] arguments)
    {
        var path = Path.Combine(AppContext.BaseDirectory, program);
        if (!File.Exists(path)) return false;
        try
        {
            using var p = Process.Start(new ProcessStartInfo(path, arguments) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = AppContext.BaseDirectory });
            return p is not null;
        }
        catch (System.ComponentModel.Win32Exception) { return false; }
    }
}
