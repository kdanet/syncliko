using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;

namespace Syncliko.Agent;

/// <summary>The local API, the same as in linux/crates/cli/src/api.rs: JSON, one object per line, over a pipe only its owner can open. The window
/// and the command line use it alike.</summary>
[JsonPolymorphic(TypeDiscriminatorPropertyName = "do")]
[JsonDerivedType(typeof(Status), "status")]
[JsonDerivedType(typeof(Pair), "pair")]
[JsonDerivedType(typeof(Join), "join")]
[JsonDerivedType(typeof(Answer), "answer")]
[JsonDerivedType(typeof(FindNearby), "nearby")]
[JsonDerivedType(typeof(Remove), "remove")]
[JsonDerivedType(typeof(Adopt), "adopt")]
[JsonDerivedType(typeof(Leave), "leave")]
[JsonDerivedType(typeof(StartOver), "startOver")]
[JsonDerivedType(typeof(Switch), "switch")]
[JsonDerivedType(typeof(Pause), "pause")]
[JsonDerivedType(typeof(Copy), "copy")]
[JsonDerivedType(typeof(Paste), "paste")]
[JsonDerivedType(typeof(Give), "give")]
[JsonDerivedType(typeof(Send), "send")]
[JsonDerivedType(typeof(AllowFile), "allowFile")]
[JsonDerivedType(typeof(CancelFile), "cancelFile")]
[JsonDerivedType(typeof(FindFiles), "files")]
[JsonDerivedType(typeof(ForgetFiles), "forgetFiles")]
[JsonDerivedType(typeof(Recent), "recent")]
[JsonDerivedType(typeof(Pick), "pick")]
[JsonDerivedType(typeof(Pin), "pin")]
[JsonDerivedType(typeof(Forget), "forget")]
[JsonDerivedType(typeof(Undo), "undo")]
[JsonDerivedType(typeof(Keep), "keep")]
[JsonDerivedType(typeof(Watch), "watch")]
public abstract record Request
{
    Request() { }

    public sealed record Status : Request;
    /// <summary>Opens a pairing window and follows the pairing: `invite`, `compare`, then `done` or `error`.</summary>
    public sealed record Pair(bool Nearby = false, bool? Limited = null) : Request;
    /// <summary>Joins with an invite, or a device from `nearby` by its key.</summary>
    public sealed record Join(string? Invite = null, string? Key = null, bool? Limited = null) : Request;
    /// <summary>The answer to `compare`, on the same connection.</summary>
    public sealed record Answer(bool Yes) : Request;
    public sealed record FindNearby : Request;
    public sealed record Remove(IReadOnlyList<string> Keys) : Request;
    /// <summary>"These are mine": devices that dropped out with the one that had added them.</summary>
    public sealed record Adopt(IReadOnlyList<string> Keys) : Request;
    public sealed record Leave : Request;
    public sealed record StartOver : Request;
    public sealed record Switch(string Key, bool On) : Request;
    public sealed record Pause(bool On) : Request;
    /// <param name="Data">base64</param>
    /// <param name="Here">It lies on the clipboard of this computer already. Otherwise it is put there, too, unless it is for some devices only.</param>
    public sealed record Copy(byte[] Data, string? Mime = null, bool Secret = false, IReadOnlyList<string>? To = null, bool Here = false) : Request;
    public sealed record Paste(bool Ask = false) : Request;
    /// <param name="Minutes">For so long it needn't ask again.</param>
    public sealed record Give(string Key, bool Yes, int Minutes = 0) : Request;
    /// <param name="Path">A folder goes as a zip.</param>
    public sealed record Send(string Path, string To) : Request;
    public sealed record AllowFile(string Id) : Request;
    public sealed record CancelFile(string Id) : Request;
    /// <summary>The last files, the newest first.</summary>
    public sealed record FindFiles : Request;
    /// <summary>Takes files that are through off that list; without ids all of them.</summary>
    public sealed record ForgetFiles(IReadOnlyList<string>? Ids = null) : Request;
    /// <summary>What was copied lately.</summary>
    /// <param name="Search">Only what has these words.</param>
    public sealed record Recent(string? Search = null) : Request;
    /// <summary>Puts one of these on the clipboard and sends it to the others, as if it was copied just now.</summary>
    /// <param name="Pastes">And presses Ctrl+V in the program that has the keyboard then.</param>
    public sealed record Pick(string Id, [property: JsonPropertyName("paste")] bool Pastes = false) : Request;
    public sealed record Pin(string Id, bool On) : Request;
    /// <summary>Without ids: all that aren't pinned.</summary>
    public sealed record Forget(IReadOnlyList<string>? Ids = null) : Request;
    /// <summary>Brings back what was removed in the last seconds.</summary>
    public sealed record Undo : Request;
    /// <summary>Settings of Recent; what isn't there stays as it is.</summary>
    public sealed record Keep(int? Limit = null, bool? Hides = null, string? Shortcut = null) : Request;
    /// <summary>Every event from now on.</summary>
    public sealed record Watch : Request;

    /// <exception cref="JsonException">Not a request.</exception>
    public static Request Parse(string line) => ApiJson.Read(line, RequestJson.Lines.Request);
    public byte[] ToLine() => ApiJson.Line(this, RequestJson.Lines.Request);
}

public sealed record DeviceInfo(
    string Key, string Name, string Os, string State, bool Limited, long Seen, bool On, bool Informed, IReadOnlyList<string> Networks,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? AddedBy = null); // not there for the one that started the network

/// <summary>Something in Recent.</summary>
/// <param name="Id">SHA-256 of the content</param>
/// <param name="Sent">Copied here; otherwise it came from `Peer`.</param>
/// <param name="Preview">The beginning of a text on one line. Empty for a hidden secret.</param>
/// <param name="File">Where the content is.</param>
/// <param name="Excerpt">The words around what was searched for, if one wouldn't see them at the beginning.</param>
public sealed record RecentClip(string Id, string Kind, string Mime, bool Secret, long Size, long At, bool Sent, bool Pinned, string Preview, string File,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Peer = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Excerpt = null);

[JsonPolymorphic(TypeDiscriminatorPropertyName = "is")]
[JsonDerivedType(typeof(Ok), "ok")]
[JsonDerivedType(typeof(Failed), "error")]
[JsonDerivedType(typeof(Status), "status")]
[JsonDerivedType(typeof(Invite), "invite")]
[JsonDerivedType(typeof(Compare), "compare")]
[JsonDerivedType(typeof(Done), "done")]
[JsonDerivedType(typeof(Nearby), "nearby")]
[JsonDerivedType(typeof(Sent), "sent")]
[JsonDerivedType(typeof(Transfer), "transfer")]
[JsonDerivedType(typeof(Clip), "clip")]
[JsonDerivedType(typeof(Changed), "changed")]
[JsonDerivedType(typeof(Offered), "offered")]
[JsonDerivedType(typeof(Asked), "asked")]
[JsonDerivedType(typeof(File), "file")]
[JsonDerivedType(typeof(Joined), "joined")]
[JsonDerivedType(typeof(Removed), "removed")]
[JsonDerivedType(typeof(Delivered), "delivered")]
[JsonDerivedType(typeof(Notice), "notice")]
[JsonDerivedType(typeof(Files), "files")]
[JsonDerivedType(typeof(Recent), "recent")]
[JsonDerivedType(typeof(RecentChanged), "recentChanged")]
[JsonDerivedType(typeof(Updates), "updates")]
public abstract record Answer
{
    Answer() { }

    public sealed record Ok : Answer;
    public sealed record Failed(string Message, string Code = "") : Answer;
    public sealed record Status(string Key, string Name, int Port, bool Paused, bool Limited, IReadOnlyList<string> Networks, IReadOnlyList<DeviceInfo> Devices, IReadOnlyList<DeviceInfo> Orphans) : Answer;
    public sealed record Invite(string Url) : Answer;
    public sealed record Compare(string Digits, string Name, string Os, int Devices, bool Adds, bool Limited) : Answer;
    public sealed record Done(string Name) : Answer;
    /// <summary>Pairs of key and name.</summary>
    public sealed record Nearby(IReadOnlyList<string[]> Devices) : Answer;
    public sealed record Sent(int Devices) : Answer;
    public sealed record Transfer(string Id) : Answer;
    /// <param name="Data">base64</param>
    public sealed record Clip(string Id, string Kind, string Mime, bool Secret, long CopiedAt, string From, byte[] Data, bool Apply) : Answer;

    public sealed record Files([property: JsonPropertyName("files")] IReadOnlyList<File> All) : Answer;
    /// <param name="Clips">Pinned ones first, the newest first in each group.</param>
    /// <param name="Limit">How many are kept besides the pinned ones.</param>
    /// <param name="Hides">Secrets are hidden until somebody wants to see them.</param>
    /// <param name="Shortcut">The keys for quick paste; empty: none.</param>
    /// <param name="Refused">Another program has these keys.</param>
    /// <param name="Undoable">How many could be brought back.</param>
    /// <param name="Alone">There is no other device, so nothing is kept.</param>
    public sealed record Recent(IReadOnlyList<RecentClip> Clips, int Limit, bool Hides, string Shortcut, bool Refused, [property: JsonPropertyName("removed")] int Undoable, bool Paused, bool Alone) : Answer;

    // Events only
    public sealed record RecentChanged : Answer;
    public sealed record Changed : Answer;
    public sealed record Offered(string Id, string Kind, string Mime, bool Secret, long CopiedAt, string From, byte[] Data) : Answer;
    public sealed record Asked(string Key, string Name) : Answer;
    /// <param name="State">preparing (a folder is being packed), waiting, asking, moving, done or failed</param>
    /// <param name="Path">What is sent, or where a received one is.</param>
    public sealed record File(string Id, string Peer, string PeerName, string Name, long? Size, long Bytes, bool Sending, string State, string? Path, string? Error, long At) : Answer;
    public sealed record Joined(string Name, string By) : Answer;
    public sealed record Removed(string By) : Answer;
    public sealed record Delivered(string Id, string To) : Answer;
    public sealed record Notice(string Message) : Answer;

    /// <summary>Never from the service: what `syncliko updates --json` prints.</summary>
    public sealed record Updates(string Version, string? Available, string? Page, bool Automatic) : Answer;

    /// <exception cref="JsonException">Not an answer.</exception>
    public static Answer Parse(string line) => ApiJson.Read(line, AnswerJson.Lines.Answer);
    public byte[] ToLine() => ApiJson.Line(this, AnswerJson.Lines.Answer);
    public string ToJson() => JsonSerializer.Serialize(this, AnswerJson.Lines.Answer);
}

/// <summary>Written at compile time instead of by reflection, which a program compiled ahead of time doesn't have. Two of them, because names repeat.</summary>
[JsonSerializable(typeof(Request))]
sealed partial class RequestJson : JsonSerializerContext { public static RequestJson Lines { get; } = new(ApiJson.Options); }

[JsonSerializable(typeof(Answer))]
sealed partial class AnswerJson : JsonSerializerContext { public static AnswerJson Lines { get; } = new(ApiJson.Options); }

static class ApiJson
{
    public static JsonSerializerOptions Options => new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true,
        AllowOutOfOrderMetadataProperties = true, // others needn't write `do` first
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping, // it never ends up in a web page, and `+` in base64 would take six bytes
    };

    public static T Read<T>(string line, JsonTypeInfo<T> type)
    {
        try { return JsonSerializer.Deserialize(line, type) ?? throw new JsonException("nothing in it"); }
        // Without `do` or `is` it doesn't know which record to make, and says so in this way.
        catch (NotSupportedException e) { throw new JsonException(e.Message, e); }
    }

    public static byte[] Line<T>(T value, JsonTypeInfo<T> type) => [.. JsonSerializer.SerializeToUtf8Bytes(value, type), (byte)'\n'];
}
