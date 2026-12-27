using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using Syncliko.Agent;
using Windows.Win32;
using Windows.Win32.System.Com;

static class Program
{
    static int Main(string[] arguments)
    {
        var (command, json) = Arguments.Parse(arguments);
        if (command is Command.Run) WindowsConsole.LetGo();
        // Notifications come back through COM. As long as this thread is in its big apartment, all threads of the pool are.
        PInvoke.CoInitializeEx(COINIT.COINIT_MULTITHREADED);
        return Do(command, json).GetAwaiter().GetResult();
    }

    static async Task<int> Do(Command command, bool json)
    {
        var terminal = WindowsConsole.Open();
        Console.SetError(terminal.Say); // UTF-8 in files, whatever the screen uses
        try
        {
            switch (command)
            {
                case Command.Print p:
                    if (p.IsError) terminal.Say.WriteLine(p.Text); else terminal.PrintLine(p.Text);
                    return p.IsError ? 2 : 0;
                case Command.Run r: return await Serve(r).ConfigureAwait(false);
                case Command.Manage m: return Manage(m.What, terminal);
                case Command.Updates u: return await Look(u, WindowsMachine.Updates(), terminal, json).ConfigureAwait(false);
                default: return await new Commands(WindowsMachine.This(), terminal, json, new Options(Headless: !Environment.UserInteractive)).Run(command).ConfigureAwait(false);
            }
        }
        catch (Exception e) when (e is Failure or IOException or UnauthorizedAccessException or System.Security.Cryptography.CryptographicException or System.Text.Json.JsonException or InvalidDataException or System.ComponentModel.Win32Exception)
        {
            terminal.Say.WriteLine($"syncliko: {e.Message}");
            return e is Failure f ? f.Code : 1;
        }
    }

    /// <summary>`syncliko run`: until somebody chooses "Quit", presses Ctrl+C or signs out.</summary>
    static async Task<int> Serve(Command.Run r)
    {
        var quit = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        using var said = new ManualResetEventSlim();
        void Quit() => quit.TrySetResult();
        // Windows ends the program when this returns, and the other devices should hear a goodbye first.
        void End() { Quit(); said.Wait(4_000); }

        // Over SSH there is no desktop, and nobody to answer questions.
        var headless = r.Headless || !Environment.UserInteractive;
        var machine = WindowsMachine.This();
        Bonjour? bonjour = null;
        machine = machine with { Discovery = () => bonjour = new Bonjour() };
        await using var service = await Service.Start(machine, new Options(headless, r.Port, r.Name, !r.NoDiscovery)).ConfigureAwait(false);
        var node = service.Node;
        using var stop = StopSignal.Listen(Quit);
        Console.Error.WriteLine($"Syncliko runs on port {node.Port}. Received files go to {machine.Received}");

        Power.Watch(() => node.SleepAsync().Wait(1_500), node.Wake);
        // Several at once while a network comes up.
        using var settled = new Timer(_ => { bonjour?.Restart(); node.Wake(); });
        void Changed(object? sender, EventArgs e) => settled.Change(1_500, Timeout.Infinite);
        NetworkChange.NetworkAddressChanged += Changed;
        using var c = PosixSignalRegistration.Create(PosixSignal.SIGINT, s => { s.Cancel = true; Quit(); });
        using var closed = PosixSignalRegistration.Create(PosixSignal.SIGHUP, _ => End());
        using var shutdown = PosixSignalRegistration.Create(PosixSignal.SIGTERM, _ => End());

        using var windows = headless ? null : new WindowsDesktop(Quit, End);
        var desktop = windows is null ? null : windows.Desktop = new Desktop(service, windows, new Wic());
        using var over = new CancellationTokenSource();
        // Not on a server, where nobody would see it, nor in a second instance.
        if (desktop is not null && WindowsMachine.Suffix.Length == 0) _ = WindowsMachine.Updates().Watch(desktop.Newer, over.Token);
        await quit.Task.ConfigureAwait(false);
        await over.CancelAsync().ConfigureAwait(false);
        NetworkChange.NetworkAddressChanged -= Changed;
        settled.Change(Timeout.Infinite, Timeout.Infinite);
        await service.DisposeAsync().ConfigureAwait(false);
        said.Set();
        if (desktop is not null) await desktop.DisposeAsync().ConfigureAwait(false);
        return 0;
    }

    static async Task<int> Look(Command.Updates u, Syncliko.Client.Updates updates, Terminal terminal, bool json)
    {
        if (u.Automatic is { } on) updates.Memory.Automatic = on;
        else if (!await updates.Check().ConfigureAwait(false)) throw new Failure(5, "GitHub can't be reached");
        if (json) terminal.PrintLine(new Answer.Updates(updates.Version, updates.Available, updates.Available is null ? null : updates.Page.AbsoluteUri, updates.Memory.Automatic).ToJson());
        else if (updates.Available is { } v) terminal.PrintLine($"Syncliko {v} is out, this is {updates.Version}: {updates.Page}");
        else if (u.Automatic is null) terminal.PrintLine($"Syncliko {updates.Version} is the newest.");
        return 0;
    }

    static int Manage(string what, Terminal terminal)
    {
        if (what != "stop") WindowsMachine.SetAutostart(what == "install");
        if (what != "install")
        {
            if (AgentWindow.Stop(WindowsMachine.Suffix) && StopSignal.Send()) return 0;
            terminal.Say.WriteLine("syncliko: it doesn't stop");
            return 1;
        }
        // Without a window and without this console: it stays when the console closes. If it runs already, the second one ends by itself.
        WindowsConsole.KeepHandles();
        using var _ = Process.Start(new ProcessStartInfo(Environment.ProcessPath!, ["run"]) { UseShellExecute = false, CreateNoWindow = true, WorkingDirectory = AppContext.BaseDirectory });
        terminal.Say.WriteLine("Syncliko runs now and after every sign-in.");
        return 0;
    }
}
