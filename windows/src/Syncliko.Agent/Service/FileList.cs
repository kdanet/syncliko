using System.Text.Json;
using System.Text.Json.Serialization;
using Syncliko.Network;

namespace Syncliko.Agent;

/// <summary>A file on its way or through, as files.json has it.</summary>
sealed record FileItem
{
    public required string Id { get; init; }
    public required string Peer { get; init; }
    public string PeerName { get; init; } = "";
    public required string Name { get; init; }
    public long? Size { get; init; }
    public long Bytes { get; init; }
    public bool Sending { get; init; }
    /// <summary>preparing, waiting, asking, moving, done or failed.</summary>
    public required string State { get; init; }
    public string? Path { get; init; }
    public string? Error { get; init; }
    /// <summary>Wall clock in ms.</summary>
    public long At { get; init; }
    [JsonIgnore] public bool IsOver => State is "done" or "failed";
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, RespectNullableAnnotations = true)]
[JsonSerializable(typeof(List<FileItem>))]
sealed partial class FileListJson : JsonSerializerContext;

/// <summary>The last files, for the window: it may open while one is on its way, or a day after one came. May be used on any thread.</summary>
sealed class FileList
{
    const int Most = 20;
    readonly string _path;
    readonly Lock _lock = new();
    List<FileItem> _all = [];

    public FileList(string state)
    {
        _path = Path.Combine(state, "files.json");
        try { _all = JsonSerializer.Deserialize(File.ReadAllBytes(_path), FileListJson.Default.ListFileItem) ?? []; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException) { }
        // The program ended in the middle. What other devices send they offer again, under the same id.
        _all = [.. _all.Where(f => f is not null).Select(f => f.IsOver ? f : f with { State = "failed", Error = "interrupted" })];
    }

    /// <summary>The newest first.</summary>
    public IReadOnlyList<FileItem> All { get { lock (_lock) return [.. _all]; } }

    public void Put(FileItem f)
    {
        lock (_lock)
        {
            var i = _all.FindIndex(o => o.Id == f.Id);
            var isProgress = i >= 0 && _all[i].State == f.State;
            if (i >= 0) _all[i] = f; else _all.Insert(0, f);
            while (_all.Count > Most && _all.FindLastIndex(o => o.IsOver) is >= 0 and var old) _all.RemoveAt(old);
            // Not for every piece of a file.
            if (!isProgress) Save();
        }
    }

    /// <summary>Without ids: all that are over. One on its way stays in any case.</summary>
    public void Forget(IReadOnlyList<string> ids)
    {
        lock (_lock) { _all.RemoveAll(f => f.IsOver && (ids.Count == 0 || ids.Contains(f.Id))); Save(); }
    }

    void Save()
    {
        try { PrivateFile.Write(_path, JsonSerializer.SerializeToUtf8Bytes(_all, FileListJson.Default.ListFileItem)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Console.Error.WriteLine($"syncliko: {e.Message}"); } // a list isn't worth more
    }
}
