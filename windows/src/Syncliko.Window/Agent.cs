using System.Security.Principal;
using Syncliko.Client;

namespace Syncliko.Ui;

/// <summary>The agent of this user: syncliko.exe from the same folder.</summary>
static class Agent
{
    public const string Program = "syncliko.exe";
    public const string Argument = "run";
    /// <summary>One icon on the taskbar for the window, however it was started: the shortcut in the start menu has the same id.</summary>
    public const string UserModelId = "io.github.kdanet.Syncliko";

    public static AgentClient Connect()
    {
        using var me = WindowsIdentity.GetCurrent();
        return new AgentClient(new AgentPipe($"syncliko-{me.User}", () => AgentPipe.StartBeside(Program, Argument)).Connect);
    }
}
