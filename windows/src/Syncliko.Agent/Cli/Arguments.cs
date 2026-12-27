namespace Syncliko.Agent;

/// <summary>What the command line can be told. The same commands and options as on Linux, except for `agent`: here `run` does both.</summary>
abstract record Command
{
    Command() { }

    public sealed record Pair(bool Nearby, bool? Limited) : Command;
    public sealed record Join(bool Nearby) : Command;
    public sealed record Devices : Command;
    public sealed record Remove(IReadOnlyList<string> Device, bool Yes) : Command;
    public sealed record Adopt(IReadOnlyList<string> Device) : Command;
    public sealed record Leave(bool Yes) : Command;
    public sealed record StartOver(bool Yes) : Command;
    public sealed record Copy(bool Secret, IReadOnlyList<string> To, string? Type) : Command;
    public sealed record Paste(bool Reveal, bool NoNewline) : Command;
    public sealed record Allow(string Device, bool No) : Command;
    public sealed record Send(IReadOnlyList<string> File, string To) : Command;
    public sealed record Watch : Command;
    public sealed record Status : Command;
    public sealed record Pause : Command;
    public sealed record Resume : Command;
    public sealed record Run(bool Headless, int? Port, string? Name, bool NoDiscovery) : Command;
    /// <summary>Null: look now. Otherwise whether to look once a day.</summary>
    public sealed record Updates(bool? Automatic) : Command;
    /// <summary>`install`, `remove` or `stop`.</summary>
    public sealed record Manage(string What) : Command;
    /// <summary>Print this and stop. With `IsError` somebody mistyped.</summary>
    public sealed record Print(string Text, bool IsError = false) : Command;

    /// <summary>These make no sense without the running service. The others start one for as long as they take.</summary>
    public bool NeedsService => this is Watch or Allow or Status or Pause or Resume;
}

static class Arguments
{
    /// <summary>A mistake of whoever typed: exit code 2.</summary>
    sealed class Mistake(string message) : Exception(message);

    const string Usage = "Usage: syncliko [--json] <command>";

    public static readonly string Help = $"""
        One clipboard for all your devices, without an account

        {Usage}

        Commands:
          pair       Show a code that another device scans or pastes
                       --nearby   let computers on the local network find this one instead, and compare digits
                       --full     the new device is a full one, even if it's a server
                       --limited  the new device gets nothing by itself and can't add others
          join       Join the network of a device that shows a code. The invite is read from standard input
                       --nearby   pick a device on the local network instead
          devices    List your devices
          remove     Remove devices: syncliko remove <device>... [-y]
          adopt      Take back devices that dropped out together with the one that had added them
          leave      Leave the network [-y]
          start-over Forget the network and begin a new one. The other devices have to be paired again [-y]
          copy       Copy standard input to your devices
                       --secret   it's a password or the like: hide it in lists
                       --to <device>  only to this device
                       --type <type>  the type of an image, if it isn't recognised
          paste      Print what was copied last
                       --reveal   show a secret on the screen
                       -n, --no-newline  don't end with a line break on a terminal
          allow      Give the clipboard to a server that asks for it: syncliko allow <device> [--no]
          send       Send files: syncliko send <file>... --to <device>
          watch      Print everything that happens
          status     Whether the service runs and who is connected
          pause      Stop syncing on this device
          resume     Go on
          run        Run the service with its icon next to the clock
                       --headless      without icon and clipboard, as a limited device
                       --port <port>   --name <name>
                       --no-discovery  neither announce this device on the local network nor look for others
          updates    Look for a newer Syncliko on GitHub
                       --automatic on|off  whether to look once a day
          service    install: start the service now and with Windows; remove: don't;
                       stop: only until the next start

        Options:
          --json         Machine-readable output
          -h, --help     Print this
          -V, --version  Print the version
        """;

    public static (Command Command, bool Json) Parse(IReadOnlyList<string> arguments)
    {
        try
        {
            var a = new Reader(arguments);
            return (Read(a), a.Json);
        }
        catch (Mistake e) { return (new Command.Print($"syncliko: {e.Message}\n\n{Usage}\nFor more information, try `syncliko --help`.", true), false); }
    }

    static Command Read(Reader a)
    {
        if (a.Flag("--help", "-h")) return new Command.Print(Help);
        if (a.Flag("--version", "-V")) return new Command.Print($"syncliko {Service.Version}");
        if (a.Word() is not { } name) return a.Rest is [var o, ..] ? throw new Mistake($"unknown option {o}") : new Command.Print(Help, true);
        Command c = name switch
        {
            "pair" => Pair(a),
            "join" => new Command.Join(a.Flag("--nearby")),
            "devices" => new Command.Devices(),
            "remove" => new Command.Remove(a.Words(), a.Flag("--yes", "-y")),
            "adopt" => new Command.Adopt(a.Words()),
            "leave" => new Command.Leave(a.Flag("--yes", "-y")),
            "start-over" => new Command.StartOver(a.Flag("--yes", "-y")),
            "copy" => new Command.Copy(a.Flag("--secret"), a.Values("--to"), a.Value("--type")),
            "paste" => new Command.Paste(a.Flag("--reveal"), a.Flag("--no-newline", "-n")),
            "allow" => Allow(a),
            "send" => Send(a),
            "watch" => new Command.Watch(),
            "status" => new Command.Status(),
            "pause" => new Command.Pause(),
            "resume" => new Command.Resume(),
            "run" => Run(a),
            "updates" => new Command.Updates(a.Value("--automatic") switch { null => null, "on" => true, "off" => false, _ => throw new Mistake("--automatic is `on` or `off`") }),
            "service" => a.Word() is { } what and ("install" or "remove" or "stop") ? new Command.Manage(what) : throw new Mistake("service needs `install`, `remove` or `stop`"),
            "help" => new Command.Print(Help),
            _ => throw new Mistake($"unknown command {name}"),
        };
        if (c is not Command.Print && a.Left is { } left) throw new Mistake($"unexpected {left}");
        return c;
    }

    static Command.Pair Pair(Reader a)
    {
        var (full, limited) = (a.Flag("--full"), a.Flag("--limited"));
        if (full && limited) throw new Mistake("--full and --limited exclude each other");
        return new(a.Flag("--nearby"), full ? false : limited ? true : null);
    }

    static Command.Allow Allow(Reader a)
    {
        var no = a.Flag("--no");
        return new(a.Word() ?? throw new Mistake("allow needs a device"), no);
    }

    static Command.Send Send(Reader a)
    {
        var to = a.Value("--to") ?? throw new Mistake("send needs --to <device>");
        var files = a.Words();
        return new(files.Count > 0 ? files : throw new Mistake("send needs a file"), to);
    }

    static Command.Run Run(Reader a)
    {
        a.Flag("-Embedding"); // Windows adds this when it starts us for a click on a notification
        int? port = null;
        if (a.Value("--port") is { } p) port = ushort.TryParse(p, out var n) ? n : throw new Mistake($"{p} isn't a port");
        return new(a.Flag("--headless"), port, a.Value("--name"), a.Flag("--no-discovery"));
    }

    /// <summary>Takes options out of the line one by one, wherever they stand. After `--` everything is a word.</summary>
    sealed class Reader
    {
        readonly List<string> _options = [], _words = [];
        static readonly string[] WithValue = ["--to", "--type", "--port", "--name", "--automatic"];

        public bool Json { get; }
        public IReadOnlyList<string> Rest => _options;
        public string? Left => _options.Count > 0 ? "option " + _options[0] : _words.Count > 0 ? $"“{_words[0]}”" : null;

        public Reader(IReadOnlyList<string> all)
        {
            for (var i = 0; i < all.Count; i++)
            {
                if (all[i] == "--") { _words.AddRange(all.Skip(i + 1)); break; }
                if (!all[i].StartsWith('-') || all[i] == "-") { _words.Add(all[i]); continue; }
                // A value goes along with its option, as --option=value.
                if (WithValue.Contains(all[i])) _options.Add(i + 1 < all.Count ? $"{all[i]}={all[++i]}" : throw new Mistake($"{all[i]} needs a value"));
                else _options.Add(all[i]);
            }
            Json = Flag("--json");
        }

        public bool Flag(string name, string? brief = null) => _options.RemoveAll(o => o == name || o == brief) > 0;

        public IReadOnlyList<string> Values(string name)
        {
            var found = _options.Where(o => o.StartsWith(name + "=", StringComparison.Ordinal)).ToList();
            _options.RemoveAll(found.Contains);
            return [.. found.Select(o => o[(name.Length + 1)..])];
        }

        public string? Value(string name) => Values(name) switch { [] => null, [var v] => v, _ => throw new Mistake($"{name} can be there only once") };

        public string? Word()
        {
            if (_words.Count == 0) return null;
            var w = _words[0];
            _words.RemoveAt(0);
            return w;
        }

        public IReadOnlyList<string> Words()
        {
            string[] all = [.. _words];
            _words.Clear();
            return all;
        }
    }
}
