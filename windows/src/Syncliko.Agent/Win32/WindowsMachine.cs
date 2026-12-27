using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;
using System.IO.Pipes;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using Syncliko.Network;
using Windows.Win32;
using Windows.Win32.Foundation;
using Windows.Win32.Security;
using Windows.Win32.Storage.FileSystem;
using Windows.Win32.System.Pipes;

namespace Syncliko.Agent;

/// <summary>Where this user's things are on Windows, and who may touch them.</summary>
static class WindowsMachine
{
    /// <summary>For tests and second instances: a folder of its own, and with it another key and another pipe.</summary>
    static readonly string? Home = Environment.GetEnvironmentVariable("SYNCLIKO_HOME") is { Length: > 0 } h ? Path.GetFullPath(h) : null;
    internal static string Suffix => Home is null ? "" : "-" + Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(Home.ToUpperInvariant())))[..12];

    static readonly SecurityIdentifier Me = GetMe();
    static SecurityIdentifier GetMe() { using var i = WindowsIdentity.GetCurrent(); return i.User!; }

    public static Machine This()
    {
        var folder = Home ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Syncliko");
        var name = $"syncliko-{Me}{Suffix}";
        return new Machine
        {
            Folder = folder,
            Received = Downloads(),
            Identity = () => { MakePrivate(folder); return CngIdentity.Open("Syncliko device" + Suffix); },
            Discovery = () => new Bonjour(),
            Pipe = first => MakePipe(name, first),
            Connect = () => Connect(name),
            Arrived = MarkAsForeign,
        };
    }

    public static Syncliko.Client.Updates Updates() => new(new Syncliko.Client.UpdateMemory(), Service.Version, Syncliko.Client.Updates.Asset, Syncliko.Client.Updates.GitHub(Service.Version));

    /// <summary>The folder for downloads, wherever the user has moved it.</summary>
    static unsafe string Downloads()
    {
        if (Environment.GetEnvironmentVariable("SYNCLIKO_RECEIVED") is { Length: > 0 } own) return own;
        var id = PInvoke.FOLDERID_Downloads;
        PWSTR path = default;
        try { if (PInvoke.SHGetKnownFolderPath(&id, 0, default, &path).Succeeded) return path.ToString(); }
        finally { PInvoke.CoTaskMemFree(path.Value); }
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    }

    /// <summary>Only for this user and Windows itself, whatever the folder above allows.</summary>
    internal static void MakePrivate(string folder)
    {
        const InheritanceFlags all = InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit;
        var s = new DirectorySecurity();
        s.SetAccessRuleProtection(isProtected: true, preserveInheritance: false);
        foreach (var who in new[] { Me, new SecurityIdentifier(WellKnownSidType.LocalSystemSid, null) })
            s.AddAccessRule(new FileSystemAccessRule(who, FileSystemRights.FullControl, all, PropagationFlags.None, AccessControlType.Allow));
        var d = new DirectoryInfo(folder);
        if (d.Exists) d.SetAccessControl(s); else d.Create(s);
    }

    /// <exception cref="IOException">There is one of that name already, or Windows doesn't want to.</exception>
    static unsafe NamedPipeServerStream MakePipe(string name, bool first)
    {
        // Not PipeOptions.CurrentUserOnly: for an administrator that would mean all administrators.
        var s = new PipeSecurity();
        s.SetOwner(Me);
        s.AddAccessRule(new PipeAccessRule(Me, PipeAccessRights.FullControl, AccessControlType.Allow));
        // Without a buffer whoever writes would wait until the other one reads.
        const int buffer = 65_536;
        // .NET can't refuse other computers, and pipes are open to the network: whoever knows this user's password could read files through ours.
        HANDLE pipe;
        fixed (byte* security = s.GetSecurityDescriptorBinaryForm())
        fixed (char* path = $@"\\.\pipe\{name}")
        {
            var a = new SECURITY_ATTRIBUTES { nLength = (uint)sizeof(SECURITY_ATTRIBUTES), lpSecurityDescriptor = security };
            var how = FILE_FLAGS_AND_ATTRIBUTES.PIPE_ACCESS_DUPLEX | FILE_FLAGS_AND_ATTRIBUTES.FILE_FLAG_OVERLAPPED | (first ? FILE_FLAGS_AND_ATTRIBUTES.FILE_FLAG_FIRST_PIPE_INSTANCE : 0);
            pipe = PInvoke.CreateNamedPipe(path, how, NAMED_PIPE_MODE.PIPE_TYPE_BYTE | NAMED_PIPE_MODE.PIPE_REJECT_REMOTE_CLIENTS, PInvoke.PIPE_UNLIMITED_INSTANCES, buffer, buffer, 0, &a);
        }
        if (pipe == -1) throw new IOException(new System.ComponentModel.Win32Exception().Message);
        return new NamedPipeServerStream(PipeDirection.InOut, isAsync: true, isConnected: false, new SafePipeHandle(pipe, ownsHandle: true));
    }

    /// <exception cref="Failure">Somebody else has made a pipe of that name.</exception>
    static async Task<Stream?> Connect(string name)
    {
        // Identification: the service may see who asks, but not act for them.
        var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut, PipeOptions.Asynchronous, TokenImpersonationLevel.Identification);
        try
        {
            await pipe.ConnectAsync(300).ConfigureAwait(false);
            if (Me.Equals(pipe.GetAccessControl().GetOwner(typeof(SecurityIdentifier)))) return pipe;
        }
        catch (Exception e) when (e is TimeoutException or IOException) { await pipe.DisposeAsync().ConfigureAwait(false); return null; }
        catch (UnauthorizedAccessException) { }
        await pipe.DisposeAsync().ConfigureAwait(false);
        throw new Failure(1, "another user's program answers instead of Syncliko");
    }

    /// <summary>The Mark of the Web: Windows then asks before it runs the file, and Office opens it protected. It may be yours, but where the other device has it from
    /// nobody knows. It belongs to the file and stays when that is renamed.</summary>
    internal static void MarkAsForeign(string path)
    {
        try { File.WriteAllText(path + ":Zone.Identifier", "[ZoneTransfer]\r\nZoneId=3\r\n"); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or NotSupportedException) { } // a drive without room for it, FAT for example
    }

    // ---- starting with Windows. The window and the installer write the same value.

    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    /// <summary>Where Task Manager and the Settings app keep their "off".</summary>
    const string ApprovedKey = @"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";

    public static void SetAutostart(bool on)
    {
        using var run = Registry.CurrentUser.CreateSubKey(RunKey);
        using var approved = Registry.CurrentUser.OpenSubKey(ApprovedKey, writable: true);
        if (on) run.SetValue("Syncliko", $"\"{Environment.ProcessPath}\" run"); else run.DeleteValue("Syncliko", throwOnMissingValue: false);
        approved?.DeleteValue("Syncliko", throwOnMissingValue: false);
    }
}
