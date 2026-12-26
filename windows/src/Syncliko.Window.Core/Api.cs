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
                "clip" or "offered" or "delivered" => new Copied(),
                _ => new Answer(),
            };
        }
        catch (Exception e) when (e is JsonException or KeyNotFoundException or InvalidOperationException) { return null; }
    }
}

public sealed record Fine : Answer;

/// <summary>Something was copied somewhere. The window shows no clips.</summary>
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

/// <summary>A file on its way. State: waiting, asking, moving, done or failed.</summary>
public sealed record Transfer(string Id, string Name, string State) : Answer
{
    public long? Size { get; init; }
    public long Bytes { get; init; }
    public bool Sending { get; init; }
    public string? Path { get; init; }
    public string? Error { get; init; }
}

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
sealed partial class Wire : JsonSerializerContext;
