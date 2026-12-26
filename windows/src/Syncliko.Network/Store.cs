using System.Text.Json;
using System.Text.Json.Serialization;

namespace Syncliko.Network;

/// <summary>What we know about a device besides the statements.</summary>
sealed class Known
{
    public string Name { get; set; } = "";
    public string Os { get; set; } = "";
    public List<Endpoint> Endpoints { get; set; } = [];
    public ulong Seen { get; set; }
    /// <summary>Nothing goes there or comes from there.</summary>
    public bool Off { get; set; }
    /// <summary>A network it let us into, but whose statements we haven't got yet.</summary>
    public string? Promised { get; set; }
}

// `set` and not `init`, see Messages.cs.
sealed record SavedNetwork { public string Id { get; set; } = ""; public List<string[]> Statements { get; set; } = []; }

sealed record SavedState
{
    /// <summary>Whose state this is. Without that key the networks are worth nothing.</summary>
    public string? Key { get; set; }
    public string? Name { get; set; }
    public int? Port { get; set; }
    public ulong Highest { get; set; }
    public bool Paused { get; set; }
    public List<SavedNetwork> Networks { get; set; } = [];
    public Dictionary<string, Known> Devices { get; set; } = [];
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, WriteIndented = true, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(SavedState))]
[JsonSerializable(typeof(SavedIdentity))]
sealed partial class StoreJson : JsonSerializerContext;

/// <summary>What a device remembers, in state.json: its networks and the addresses of the others. The key is kept elsewhere, see <see cref="IIdentity"/>.</summary>
sealed class Store
{
    readonly string _path;
    readonly Key _me;

    public string? Name { get; private set; }
    public int? Port { get; set; }
    public ulong Highest { get; set; }
    public bool Paused { get; set; }
    public List<DeviceNetwork> Networks { get; private set; } = [];
    public SortedDictionary<Key, Known> Known { get; } = [];

    public Store(string folder, Key me)
    {
        PrivateFile.MakeFolder(folder);
        _path = Path.Combine(folder, "state.json");
        _me = me;
        if (!File.Exists(_path)) return;
        // Damaged is an error, not a fresh start: that would mean pairing everything again.
        SavedState? s;
        try { s = JsonSerializer.Deserialize(File.ReadAllBytes(_path), StoreJson.Default.SavedState); }
        catch (JsonException) { s = null; }
        if (s is null) throw new InvalidDataException("state.json is damaged");
        // The key was replaced, for instance because the folder came from another machine.
        if (s.Key is not null && s.Key != me.ToString()) return;
        (Name, Port, Highest, Paused) = (s.Name, s.Port, s.Highest, s.Paused);
        foreach (var n in s.Networks)
        {
            if (Hash.Parse(n.Id) is not { } id) continue;
            var net = DeviceNetwork.Unknown(id);
            net.Take(n.Statements.Select(p => p is [var bytes, var signature] && Crypto.Unb64(bytes) is { } b && Crypto.Unb64(signature) is { } g ? Statement.Parse(b, g) : null).OfType<Statement>());
            if (net.Count > 0) Networks.Add(net);
        }
        foreach (var (k, d) in s.Devices)
        {
            if (Key.Parse(k) is not { } key || d is null) continue;
            Known[key] = d;
            if (Hash.Parse(d.Promised) is { } id && Networks.All(n => n.Id != id)) Networks.Add(DeviceNetwork.Unknown(id));
        }
    }

    public Known Of(Key key)
    {
        if (!Known.TryGetValue(key, out var k)) Known[key] = k = new Known();
        return k;
    }

    public void Save() => PrivateFile.Write(_path, JsonSerializer.SerializeToUtf8Bytes(new SavedState
    {
        Key = _me.ToString(), Name = Name, Port = Port, Highest = Highest, Paused = Paused,
        Networks = Networks.Select(n => new SavedNetwork { Id = n.Id.ToString(), Statements = n.Statements.Select(s => new[] { Crypto.B64(s.Bytes), Crypto.B64(s.Signature) }).ToList() }).ToList(),
        Devices = Known.ToDictionary(k => k.Key.ToString(), k => k.Value),
    }, StoreJson.Default.SavedState));
}

/// <summary>Files only their owner can read. On Windows a folder in the user's profile is private already.</summary>
static class PrivateFile
{
    public static void MakeFolder(string path)
    {
        if (OperatingSystem.IsWindows()) { Directory.CreateDirectory(path); return; }
        const UnixFileMode mine = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
        Directory.CreateDirectory(path, mine);
        File.SetUnixFileMode(path, mine);
    }

    /// <summary>Replaces the file as a whole, so that it is never half written.</summary>
    public static void Write(string path, byte[] bytes)
    {
        var temporary = Path.ChangeExtension(path, "new");
        var options = new FileStreamOptions { Mode = FileMode.Create, Access = FileAccess.Write };
        if (!OperatingSystem.IsWindows()) options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        using (var f = new FileStream(temporary, options)) { f.Write(bytes); f.Flush(flushToDisk: true); }
        for (var attempt = 1; ; attempt++)
        {
            try { File.Move(temporary, path, overwrite: true); return; }
            // A virus scanner on Windows may hold the file for a moment.
            catch (Exception e) when (OperatingSystem.IsWindows() && attempt < 5 && e is IOException or UnauthorizedAccessException) { Thread.Sleep(10 * attempt); }
        }
    }
}
