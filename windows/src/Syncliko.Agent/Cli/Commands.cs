using System.Text;
using Syncliko.Client;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>The commands. The same as linux/crates/cli/src/main.rs, with the same exit codes: 1 failed, 2 wrong use, 3 no such device, 4 the
/// service doesn't run, 5 nobody is there, 6 declined, 7 not for a terminal.</summary>
sealed class Commands(Machine machine, Terminal terminal, bool json, Options once)
{
    TextWriter Say => terminal.Say;

    /// <returns>The exit code.</returns>
    public async Task<int> Run(Command command)
    {
        try
        {
            await using var c = await Agent.Open(machine, command.NeedsService ? null : once).ConfigureAwait(false);
            await Do(command, c).ConfigureAwait(false);
            return 0;
        }
        catch (Failure e)
        {
            if (e.Message.Length > 0) Say.WriteLine($"syncliko: {e.Message}");
            return e.Code;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Text.Json.JsonException or System.Security.Cryptography.CryptographicException)
        {
            Say.WriteLine($"syncliko: {e.Message}");
            return 1;
        }
    }

    /// <summary>A connection to the service, which may run for this command only.</summary>
    sealed class Agent(Lines lines, Service? own) : IAsyncDisposable
    {
        public bool IsOwn => own is not null;

        /// <param name="start">Null: don't start one.</param>
        public static async Task<Agent> Open(Machine machine, Options? start)
        {
            if (await machine.Connect().ConfigureAwait(false) is { } there) return new Agent(new Lines(there), null);
            if (start is null) throw new Failure(4, "the service isn't running; start it with `syncliko run` or `syncliko service install`");
            var own = await Service.Start(machine, start).ConfigureAwait(false);
            if (await machine.Connect().ConfigureAwait(false) is { } ours) return new Agent(new Lines(ours), own);
            await own.DisposeAsync().ConfigureAwait(false);
            throw new Failure(1, "the service doesn't answer");
        }

        public Task Tell(Request r) => lines.Say(r.ToLine());
        public async Task<Answer> Next() => Answer.Parse(await lines.Next().ConfigureAwait(false) ?? throw new Failure(1, "the service stopped"));

        public async Task<Answer> Ask(Request r)
        {
            await Tell(r).ConfigureAwait(false);
            var a = await Next().ConfigureAwait(false);
            return a is Answer.Failed e ? throw new Failure(e.Code switch { "nobody" or "noAnswer" => 5, "declined" => 6, "noDevice" => 3, _ => 1 }, e.Message) : a;
        }

        public async Task<T> Ask<T>(Request r) where T : Answer => await Ask(r).ConfigureAwait(false) as T ?? throw new Failure(1, "unexpected answer");
        public async Task<IReadOnlyList<DeviceInfo>> Devices() => (await Ask<Answer.Status>(new Request.Status()).ConfigureAwait(false)).Devices;

        /// <summary>With a service started just now, gives the devices a moment to connect.</summary>
        /// <param name="isNeeded">Without a device there is nothing to do.</param>
        public async Task Connected(bool isNeeded = true)
        {
            if (!IsOwn) return;
            for (var i = 0; i < 50; i++)
            {
                var all = await Devices().ConfigureAwait(false);
                if (all.Count == 0 && !isNeeded) return;
                if (all.Count == 0) throw new Failure(3, "no devices yet; pair one with `syncliko pair` or `syncliko join`");
                if (all.Any(d => d.State is "connected" or "overlay"))
                {
                    if (i > 0) await Task.Delay(300).ConfigureAwait(false);
                    return;
                }
                await Task.Delay(100).ConfigureAwait(false);
            }
        }

        public async ValueTask DisposeAsync()
        {
            await lines.DisposeAsync().ConfigureAwait(false);
            if (own is not null) await own.DisposeAsync().ConfigureAwait(false);
        }
    }

    void Json(Answer a) => terminal.PrintLine(a.ToJson());

    async Task Do(Command command, Agent c)
    {
        switch (command)
        {
            case Command.Pair p: await Pairing(c, new Request.Pair(p.Nearby, p.Limited)).ConfigureAwait(false); break;
            case Command.Join { Nearby: false }:
                await Pairing(c, new Request.Join(terminal.InIsTerminal ? await terminal.Ask("Paste the invite from the other device: ").ConfigureAwait(false) : await terminal.ReadLine().ConfigureAwait(false))).ConfigureAwait(false);
                break;
            case Command.Join: await JoinNearby(c).ConfigureAwait(false); break;
            case Command.Devices or Command.Status: await List(c, command is Command.Status).ConfigureAwait(false); break;
            case Command.Remove r: await Remove(c, r).ConfigureAwait(false); break;
            case Command.Adopt a: await c.Ask(new Request.Adopt(a.Device)).ConfigureAwait(false); break;
            case Command.Leave l:
                if (!l.Yes && !await terminal.Confirm("Leave the network? This device has to be paired again to come back.").ConfigureAwait(false)) throw new Failure(6, "");
                await c.Connected(isNeeded: false).ConfigureAwait(false); // or nobody would hear of it
                await c.Ask(new Request.Leave()).ConfigureAwait(false);
                await Task.Delay(500).ConfigureAwait(false); // for the others to hear of it
                break;
            case Command.StartOver s:
                if (!s.Yes && !await terminal.Confirm("Forget the network? All other devices have to be paired again.").ConfigureAwait(false)) throw new Failure(6, "");
                await c.Ask(new Request.StartOver()).ConfigureAwait(false);
                break;
            case Command.Copy p: await Copy(c, p).ConfigureAwait(false); break;
            case Command.Paste p: await Paste(c, p).ConfigureAwait(false); break;
            case Command.Send s: await Send(c, s).ConfigureAwait(false); break;
            case Command.Allow a: await c.Ask(new Request.Give(a.Device, !a.No)).ConfigureAwait(false); break;
            case Command.Watch:
                await c.Ask(new Request.Watch()).ConfigureAwait(false);
                while (true) Json(await c.Next().ConfigureAwait(false));
            case Command.Pause: await c.Ask(new Request.Pause(true)).ConfigureAwait(false); break;
            case Command.Resume: await c.Ask(new Request.Pause(false)).ConfigureAwait(false); break;
            default: throw new InvalidOperationException($"{command} is handled elsewhere");
        }
    }

    async Task Pairing(Agent c, Request first)
    {
        await c.Tell(first).ConfigureAwait(false);
        while (true)
        {
            switch (await c.Next().ConfigureAwait(false))
            {
                case Answer.Invite { Url: "" }: Say.WriteLine("On the other device choose “Add a device” and pick this one. Waiting for 2 minutes…"); break;
                case Answer.Invite i:
                    if (terminal.SayIsTerminal) Say.Write(Qr(i.Url));
                    Say.WriteLine("Scan the code with Syncliko on your phone, or paste this into `syncliko join` or the app on another computer:\n");
                    Say.Flush();
                    terminal.PrintLine(i.Url);
                    Say.WriteLine("\nIt works once, for 5 minutes. Don't show it to others.");
                    break;
                case Answer.Compare d:
                    var what = !d.Limited ? "They will share the clipboard, passwords included."
                        : d.Adds ? "It joins as a server: it gets only what you send to it." : "This device joins as a server: it gets only what you send to it.";
                    Say.WriteLine($"\n{d.Name} ({d.Os}) shows the same code?   {d.Digits}\n{d.Devices} devices in this network then. {what}");
                    var ok = await terminal.Confirm("Pair?").ConfigureAwait(false);
                    await c.Tell(new Request.Answer(ok)).ConfigureAwait(false);
                    if (!ok) throw new Failure(6, "not paired");
                    Say.WriteLine($"Now confirm on {d.Name}…");
                    break;
                case Answer.Done d:
                    Say.WriteLine($"Paired with {d.Name}.");
                    if (c.IsOwn) await Task.Delay(1500).ConfigureAwait(false);
                    return;
                case Answer.Failed e: throw new Failure(1, e.Message);
            }
        }
    }

    async Task JoinNearby(Agent c)
    {
        Say.WriteLine("Looking for devices that are open for pairing…");
        IReadOnlyList<string[]> found = [];
        for (var i = 0; i < 30 && found.Count == 0; i++)
        {
            if (i > 0) await Task.Delay(500).ConfigureAwait(false);
            found = (await c.Ask<Answer.Nearby>(new Request.FindNearby()).ConfigureAwait(false)).Devices;
        }
        if (found.Count == 0) throw new Failure(5, "found none. Run `syncliko pair --nearby` or open “Add a device” there");
        for (var i = 0; i < found.Count; i++) Say.WriteLine($"  {i + 1}  {found[i][1]}");
        var n = found.Count == 1 ? 1 : int.TryParse(await terminal.Ask("Which one? ").ConfigureAwait(false), out var typed) ? typed : 0;
        if (n < 1 || n > found.Count) throw new Failure(2, "no such number");
        await Pairing(c, new Request.Join(Key: found[n - 1][0])).ConfigureAwait(false);
    }

    async Task List(Agent c, bool status)
    {
        var s = await c.Ask<Answer.Status>(new Request.Status()).ConfigureAwait(false);
        if (json) { Json(s); return; }
        if (status) terminal.PrintLine($"{s.Name}, port {s.Port}{(s.Limited ? ", a server: gets only what is sent to it" : "")}{(s.Paused ? ", paused" : "")}");
        if (s.Devices.Count == 0) terminal.PrintLine("No devices yet. Add one with `syncliko pair` or `syncliko join`.");
        foreach (var d in s.Devices) terminal.PrintLine(Describe(d, Clock.Wall()));
        if (s.Orphans.Count == 0) return;
        terminal.PrintLine("\nThese dropped out with the device that had added them. Yours? `syncliko adopt <name>`");
        foreach (var d in s.Orphans) terminal.PrintLine(Describe(d, Clock.Wall()));
    }

    internal static string Describe(DeviceInfo d, long now)
    {
        var state = d.State switch { "connected" => "connected", "overlay" => "connected, not on this network", "paused" => "paused there", "off" => "switched off here", _ => $"away, {Ago(d.Seen, now)}" };
        return $"{d.Name,-24} {d.Os,-9} {state}{(d.Limited ? ", server" : "")}{(d.AddedBy is { } by ? $", added by {by}" : "")}";
    }

    static string Ago(long seen, long now) => seen == 0 ? "never seen" : (Math.Max(0, now - seen) / 60_000) switch
    {
        0 => "just now",
        < 60 and var m => $"{m} min ago",
        < 1440 and var m => $"{m / 60} h ago",
        var m => $"{m / 1440} days ago",
    };

    async Task Remove(Agent c, Command.Remove r)
    {
        var devices = await c.Devices().ConfigureAwait(false);
        var gone = r.Device.Select(d => Service.Find(devices, d)).Distinct().ToList();
        if (gone.Count == 0) throw new Failure(2, "which device?");
        var added = devices.Where(d => gone.Any(g => g.Name == d.AddedBy) && gone.All(g => g.Key != d.Key)).ToList();
        if (added.Count > 0)
        {
            Say.WriteLine($"Added by {gone[0].Name}, and staying. Remove what isn't yours along with it:");
            foreach (var d in added) Say.WriteLine($"  {d.Name} ({d.Os})");
        }
        if (!r.Yes && !await terminal.Confirm($"Remove {string.Join(", ", gone.Select(g => g.Name))}?").ConfigureAwait(false)) throw new Failure(6, "");
        await c.Connected(isNeeded: false).ConfigureAwait(false);
        await c.Ask(new Request.Remove([.. gone.Select(g => g.Key)])).ConfigureAwait(false);
        await Task.Delay(700).ConfigureAwait(false);
        var deaf = (await c.Devices().ConfigureAwait(false)).Where(d => !d.Informed && !d.Limited).Select(d => d.Name).ToList();
        if (deaf.Count > 0) Say.WriteLine($"Haven't heard yet: {string.Join(", ", deaf)}. Until they do, they may still send copies to it.");
        Say.WriteLine("Removed. It keeps what it has received; change passwords you copied if it was stolen.");
    }

    async Task Copy(Agent c, Command.Copy p)
    {
        var data = await terminal.ReadAll(Protocol.MaxClip + 1).ConfigureAwait(false);
        if (data.Length == 0) throw new Failure(2, "nothing to copy");
        await c.Connected().ConfigureAwait(false);
        var type = p.Type ?? Pictures.TypeOf(data);
        await using var watch = c.IsOwn ? await Agent.Open(machine, null).ConfigureAwait(false) : null;
        if (watch is not null) await watch.Ask(new Request.Watch()).ConfigureAwait(false);
        var a = await c.Ask<Answer.Sent>(new Request.Copy(type is null ? terminal.Unify(data) : data, type, p.Secret, p.To)).ConfigureAwait(false);
        if (json) Json(a);
        if (a.Devices == 0 && (await c.Ask<Answer.Status>(new Request.Status()).ConfigureAwait(false)).Paused)
        {
            if (p.To.Count > 0 || c.IsOwn) throw new Failure(5, "syncing is paused, so nothing was sent; go on with `syncliko resume`");
            if (!json && terminal.SayIsTerminal) Say.WriteLine("Syncing is paused, so it's only on this clipboard.");
            return;
        }
        if (a.Devices == 0 && p.To.Count > 0) throw new Failure(5, $"not connected: {string.Join(", ", p.To)}");
        if (a.Devices == 0 && c.IsOwn) throw new Failure(5, "none of your devices is connected");
        if (!json && terminal.SayIsTerminal) Say.WriteLine(a.Devices == 0 ? "Nobody is connected. It's delivered to whoever comes within 2 minutes." : $"Sent to {a.Devices} device{(a.Devices == 1 ? "" : "s")}.");
        if (watch is null) return;
        // This service ends with the command, and big copies are fetched only after they were announced. 200 KB/s is a bad Wi-Fi.
        var time = Task.Delay(TimeSpan.FromSeconds(5 + data.Length / 200_000));
        for (var left = a.Devices; left > 0;)
        {
            var next = watch.Next();
            if (await Task.WhenAny(next, time).ConfigureAwait(false) != next) throw new Failure(1, "not all of your devices have confirmed it");
            if (await next.ConfigureAwait(false) is Answer.Delivered) left--;
        }
    }

    async Task Paste(Agent c, Command.Paste p)
    {
        await c.Connected().ConfigureAwait(false);
        if (terminal.SayIsTerminal && (await c.Ask<Answer.Status>(new Request.Status()).ConfigureAwait(false)).Limited) Say.WriteLine("Waiting for your OK on one of your devices…");
        var clip = await c.Ask<Answer.Clip>(new Request.Paste()).ConfigureAwait(false);
        if (json) { Json(clip); return; }
        if (!terminal.OutIsTerminal)
        {
            await terminal.Out.WriteAsync(clip.Data).ConfigureAwait(false);
            await terminal.Out.FlushAsync().ConfigureAwait(false);
            return;
        }
        if (clip.Secret && !p.Reveal) throw new Failure(7, "it's a secret. Pipe it to a program, or use --reveal");
        if (clip.Kind == "image") throw new Failure(7, $"it's an image ({clip.Mime}, {clip.Data.Length / 1024} KB). Redirect it to a file");
        // Whatever was copied must not control the terminal.
        var text = string.Concat(Encoding.UTF8.GetString(clip.Data).Select(x => char.IsControl(x) && x is not ('\n' or '\t') ? '\ufffd' : x));
        terminal.Print(p.NoNewline || text.EndsWith('\n') ? text : text + "\n");
    }

    async Task Send(Agent c, Command.Send s)
    {
        await c.Connected().ConfigureAwait(false);
        var to = Service.Find(await c.Devices().ConfigureAwait(false), s.To).Key;
        await using var watch = await Agent.Open(machine, null).ConfigureAwait(false);
        await watch.Ask(new Request.Watch()).ConfigureAwait(false);
        var left = new HashSet<string>();
        // The service has a current folder of its own.
        foreach (var f in s.File) left.Add((await c.Ask<Answer.Transfer>(new Request.Send(Path.GetFullPath(f), to)).ConfigureAwait(false)).Id);
        while (left.Count > 0)
        {
            if (await watch.Next().ConfigureAwait(false) is not Answer.File f || !left.Contains(f.Id)) continue;
            if (json) Json(f);
            switch (f.State)
            {
                case "done":
                    left.Remove(f.Id);
                    if (!json) Say.WriteLine($"\r{f.Name}: sent      ");
                    break;
                case "failed": throw new Failure(1, $"{f.Name}: {f.Error}");
                default:
                    if (!json && terminal.SayIsTerminal) { Say.Write($"\r{f.Name}: {(f.Size > 0 ? f.Bytes * 100 / f.Size : 0)} %  "); Say.Flush(); }
                    break;
            }
        }
    }

    /// <summary>Both colours are set, or the code couldn't be scanned on a light or a dark theme.</summary>
    internal static string Qr(string url)
    {
        if (QrCode.Encode(url) is not { } code) return "";
        bool Dark(int x, int y) => x >= 0 && y >= 0 && x < code.Size && y < code.Size && code[x, y];
        var s = new StringBuilder();
        for (var y = -3; y < code.Size + 3; y += 2)
        {
            s.Append("\e[38;2;0;0;0;48;2;255;255;255m");
            for (var x = -3; x < code.Size + 3; x++) s.Append((Dark(x, y), Dark(x, y + 1)) switch { (true, true) => '█', (true, false) => '▀', (false, true) => '▄', _ => ' ' });
            s.Append("\e[0m\n");
        }
        return s.ToString();
    }
}
