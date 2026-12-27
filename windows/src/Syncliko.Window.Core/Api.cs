using System.Text.Json;
using System.Text.Json.Serialization;

namespace Syncliko.Client;

/// <summary>What the agent can be asked: one JSON object per line, as in linux/crates/cli/src/api.rs.</summary>
public sealed record Request([property: JsonPropertyOrder(-1)] string Do)
{
    public string? Key { get; init; }
    public IReadOnlyList<string>? Keys { get; init; }
    public bool? On { get; init; }
    public bool? Yes { get; init; }
    public bool? Nearby { get; init; }
    public string? Invite { get; init; }
    public string? Path { get; init; }
    public string? To { get; init; }
    public string? Id { get; init; }
    public IReadOnlyList<string>? Ids { get; init; }
    public string? Search { get; init; }
    public bool? Paste { get; init; }
    public int? Limit { get; init; }
    public bool? Hides { get; init; }
    public string? Shortcut { get; init; }

    public static Request Status() => new("status");
    public static Request Watch() => new("watch");
    public static Request Pair(bool nearby = false) => new("pair") { Nearby = nearby };
    public static Request JoinInvite(string invite) => new("join") { Invite = invite };
    public static Request JoinNearby(string key) => new("join") { Key = key };
    public static Request Answer(bool yes) => new("answer") { Yes = yes };
    public static Request FindNearby() => new("nearby");
    public static Request Remove(IReadOnlyList<string> keys) => new("remove") { Keys = keys };
    public static Request Adopt(string key) => new("adopt") { Keys = [key] };
    public static Request Leave() => new("leave");
    public static Request StartOver() => new("startOver");
    public static Request Switch(string key, bool on) => new("switch") { Key = key, On = on };
    public static Request Pause(bool on) => new("pause") { On = on };
    public static Request Send(string path, string to) => new("send") { Path = path, To = to };
    public static Request AllowFile(string id) => new("allowFile") { Id = id };
    public static Request CancelFile(string id) => new("cancelFile") { Id = id };

    public static Request Files() => new("files");
    /// <summary>Without ids all that are through.</summary>
    public static Request ForgetFiles(params string[] ids) => new("forgetFiles") { Ids = ids };
    public static Request Recent(string search = "") => new("recent") { Search = search };
    public static Request Pick(string id, bool paste) => new("pick") { Id = id, Paste = paste };
    public static Request Pin(string id, bool on) => new("pin") { Id = id, On = on };
    /// <summary>Without ids all that aren't pinned.</summary>
    public static Request Forget(params string[] ids) => new("forget") { Ids = ids };
    public static Request Undo() => new("undo");
    public static Request KeepLimit(int limit) => new("keep") { Limit = limit };
    public static Request KeepHides(bool on) => new("keep") { Hides = on };
    public static Request KeepShortcut(string keys) => new("keep") { Shortcut = keys };

    public string ToJson() => JsonSerializer.Serialize(this, Wire.Default.Request);
}

/// <summary>A device as the agent describes it. State: connected, overlay, paused, off or away.</summary>
public sealed record DeviceInfo
{
    public required string Key { get; init; }
    public required string Name { get; init; }
    public string Os { get; init; } = "";
    public string State { get; init; } = "away";
    public bool Limited { get; init; }
    public string? AddedBy { get; init; }
    public long Seen { get; init; }
    public bool On { get; init; } = true;
    public bool Informed { get; init; } = true;
}

/// <summary>An answer or an event. One the window doesn't know arrives as this class itself.</summary>
public record Answer
{
    /// <summary>Null if the line makes no sense.</summary>
    public static Answer? Parse(string line)
    {
        try
        {
            using var json = JsonDocument.Parse(line);
            var o = json.RootElement;
            return o.GetProperty("is").GetString() switch
            {
                "ok" => new Fine(),
                "error" => o.Deserialize(Wire.Default.Failed),
                "status" => o.Deserialize(Wire.Default.Status),
                "invite" => o.Deserialize(Wire.Default.Invited),
                "compare" => o.Deserialize(Wire.Default.Compare),
                "done" => o.Deserialize(Wire.Default.Paired),
                "nearby" => o.Deserialize(Wire.Default.Nearby),
                "file" => o.Deserialize(Wire.Default.Transfer),
                "notice" => o.Deserialize(Wire.Default.Notice),
                "files" => o.Deserialize(Wire.Default.FileList),
                "recent" => o.Deserialize(Wire.Default.RecentList),
                "recentChanged" => new RecentChanged(),
                "clip" or "offered" or "delivered" => new Copied(),
                _ => new Answer(),
            };
        }
        catch (Exception e) when (e is JsonException or KeyNotFoundException or InvalidOperationException) { return null; }
    }
}

public sealed record Fine : Answer;

/// <summary>Something was copied somewhere. The window hears of it by <see cref="RecentChanged"/>.</summary>
public sealed record Copied : Answer;

public sealed record Failed(string Message, string Code = "") : Answer;

public sealed record Status : Answer
{
    public string Name { get; init; } = "";
    public bool Paused { get; init; }
    public IReadOnlyList<DeviceInfo> Devices { get; init; } = [];
    public IReadOnlyList<DeviceInfo> Orphans { get; init; } = [];
}

/// <summary>Pairing is open. Without a URL the other computer finds this one by itself.</summary>
public sealed record Invited(string Url) : Answer;

/// <summary>The same digits have to be on both screens. Devices: how many the network will have.</summary>
public sealed record Compare(string Digits, string Name, long Devices, bool Adds, bool Limited) : Answer;

public sealed record Paired(string Name) : Answer;

/// <summary>Pairs of key and name.</summary>
public sealed record Nearby(IReadOnlyList<string[]> Devices) : Answer;

/// <summary>A file on its way. State: preparing (a folder is being packed), waiting, asking, moving, done or failed.</summary>
public sealed record Transfer(string Id, string Name, string State) : Answer
{
    public long? Size { get; init; }
    public long Bytes { get; init; }
    public bool Sending { get; init; }
    /// <summary>What is sent, or where a received one is.</summary>
    public string? Path { get; init; }
    public string? Error { get; init; }
    /// <summary>Key and name of the other device.</summary>
    public string Peer { get; init; } = "";
    public string PeerName { get; init; } = "";
}

public sealed record FileList([property: JsonPropertyName("files")] IReadOnlyList<Transfer> All) : Answer;

/// <summary>Something in Recent. Kind: text, url or image.</summary>
public sealed record RecentClip(string Id, string Kind)
{
    public bool Secret { get; init; }
    public long Size { get; init; }
    public long At { get; init; }
    /// <summary>Copied here; otherwise it came from Peer.</summary>
    public bool Sent { get; init; }
    public string? Peer { get; init; }
    public bool Pinned { get; init; }
    /// <summary>The beginning of a text on one line. Empty for a hidden secret.</summary>
    public string Preview { get; init; } = "";
    /// <summary>The words that were searched for, if they aren't at the beginning.</summary>
    public string? Excerpt { get; init; }
    /// <summary>Where the content is.</summary>
    public string File { get; init; } = "";
}

/// <summary>Pinned ones first, the newest first in each group.</summary>
public sealed record RecentList(IReadOnlyList<RecentClip> Clips) : Answer
{
    public int Limit { get; init; } = 30;
    public bool Hides { get; init; } = true;
    public string Shortcut { get; init; } = "";
    /// <summary>Another program has these keys.</summary>
    public bool Refused { get; init; }
    /// <summary>How many could be brought back.</summary>
    public int Removed { get; init; }
    public bool Paused { get; init; }
    /// <summary>There is no other device, so nothing is kept.</summary>
    public bool Alone { get; init; }
}

public sealed record RecentChanged : Answer;

public sealed record Notice(string Message) : Answer;

/// <summary>Written at compile time instead of by reflection.</summary>
[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(Request))]
[JsonSerializable(typeof(Failed))]
[JsonSerializable(typeof(Status))]
[JsonSerializable(typeof(Invited))]
[JsonSerializable(typeof(Compare))]
[JsonSerializable(typeof(Paired))]
[JsonSerializable(typeof(Nearby))]
[JsonSerializable(typeof(Transfer))]
[JsonSerializable(typeof(Notice))]
[JsonSerializable(typeof(FileList))]
[JsonSerializable(typeof(RecentList))]
sealed partial class Wire : JsonSerializerContext;
