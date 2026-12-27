using System.Buffers.Binary;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Syncliko.Network;

/// <summary>`[type u8][headerLength u32][payloadLength u32][header JSON][payload]`, big-endian, as in v1.</summary>
readonly record struct Frame(byte Type, byte[] Header, ReadOnlyMemory<byte> Payload)
{
    public const int Prefix = 9;
    public const int MaxHeader = 65_536;
    public const int MaxPayload = 1_048_576;

    /// <summary>Header and payload length from the first nine bytes. Null: too large.</summary>
    public static (int Header, int Payload)? Lengths(ReadOnlySpan<byte> prefix)
    {
        var header = BinaryPrimitives.ReadUInt32BigEndian(prefix[1..]);
        var payload = BinaryPrimitives.ReadUInt32BigEndian(prefix[5..]);
        return header > MaxHeader || payload > MaxPayload ? null : ((int)header, (int)payload);
    }

    public byte[] Encode()
    {
        var bytes = new byte[Prefix + Header.Length + Payload.Length];
        bytes[0] = Type;
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(1), (uint)Header.Length);
        BinaryPrimitives.WriteUInt32BigEndian(bytes.AsSpan(5), (uint)Payload.Length);
        Header.CopyTo(bytes, Prefix);
        Payload.CopyTo(bytes.AsMemory(Prefix + Header.Length));
        return bytes;
    }
}

sealed class BadFrameException(string code, byte type) : Exception($"0x{type:x2}")
{
    /// <summary>`unknownType` or `badFrame`, as it goes back to the sender.</summary>
    public string Code { get; } = code;
}

/// <summary>A frame with its header read (§4–§8). Unknown keys are ignored. Properties are declared in alphabetical order, so the JSON is sorted.</summary>
abstract record Message
{
    [JsonIgnore] public ReadOnlyMemory<byte> Payload { get; init; }

    static readonly Dictionary<byte, Type> Types = new()
    {
        [0x01] = typeof(Hello),
        [0x04] = typeof(PairStart),
        [0x05] = typeof(PairNonce),
        [0x06] = typeof(PairReveal),
        [0x07] = typeof(PairPending),
        [0x08] = typeof(PairConfirm),
        [0x09] = typeof(PairAbort),
        [0x0A] = typeof(Bye),
        [0x10] = typeof(ClipHeader),
        [0x11] = typeof(ClipChunk),
        [0x12] = typeof(Ack),
        [0x13] = typeof(Want),
        [0x20] = typeof(Ping),
        [0x21] = typeof(Pong),
        [0x30] = typeof(RequestLatest),
        [0x32] = typeof(AskClip),
        [0x40] = typeof(FileOffer),
        [0x41] = typeof(FileAccept),
        [0x42] = typeof(FileChunk),
        [0x43] = typeof(FileEnd),
        [0x44] = typeof(FileProgress),
        [0x45] = typeof(FileDone),
        [0x46] = typeof(FileCancel),
        [0x50] = typeof(NetState),
        [0x51] = typeof(NetStatement),
        [0x52] = typeof(NetDone),
        [0x53] = typeof(Peers),
        [0x54] = typeof(NetInvite),
        [0x7F] = typeof(ErrorMessage),
    };

    static readonly Dictionary<Type, byte> Codes = Types.ToDictionary(t => t.Value, t => t.Key);

    public Frame Encode()
    {
        // The header of a clip is used by itself elsewhere, so it isn't a message.
        object header = this is ClipMessage c ? c.Header : this;
        return new Frame(Codes[header.GetType()], JsonSerializer.SerializeToUtf8Bytes(header, header.GetType(), WireJson.Default), Payload);
    }

    /// <exception cref="BadFrameException"/>
    public static Message Decode(Frame f)
    {
        if (!Types.TryGetValue(f.Type, out var type)) throw new BadFrameException("unknownType", f.Type);
        object? header;
        try { header = JsonSerializer.Deserialize(f.Header, type, WireJson.Default); }
        catch (Exception e) when (e is JsonException or InvalidOperationException or FormatException) { throw new BadFrameException("badFrame", f.Type); }
        // The serializer checks every property for null, but not what is in the lists.
        var whole = header switch
        {
            ClipHeader h => !h.To.Contains(null!) && h.Only?.Contains(null!) != true,
            Hello h => !h.Features.Contains(null!) && !h.Images.Contains(null!),
            NetState s => !s.Nets.Contains(null!),
            Peers p => p.List.All(x => x is not null && !x.Endpoints.Contains(null!)),
            _ => header is not null,
        };
        if (!whole) throw new BadFrameException("badFrame", f.Type);
        return header is ClipHeader clip ? new ClipMessage(clip) { Payload = f.Payload } : (Message)header! with { Payload = f.Payload };
    }

    internal static ErrorMessage Error(string code, string message) => new() { Code = code, Message = message };
}

// `set` and not `init`: the generated reader would overwrite the values here with null when a key is missing.

sealed record Hello : Message
{
    public string AppVersion { get; set; } = "";
    public Current? Current { get; set; }
    public string DeviceName { get; set; } = "";
    public List<string> Features { get; set; } = [];
    public ulong Highest { get; set; }
    public List<string> Images { get; set; } = [];
    public string Mode { get; set; } = "";
    public ulong Now { get; set; }
    public string Os { get; set; } = "";
    public uint ProtocolVersion { get; set; }
    public string Run { get; set; } = "";
    public ulong Seq { get; set; }
}

// The first two messages of a pairing carry the same description of the sender.
sealed record PairStart : Message
{
    public string Commit { get; set; } = "";
    public uint Devices { get; set; }
    public bool Headless { get; set; }
    public string How { get; set; } = "";
    public string Name { get; set; } = "";
    public string? Net { get; set; }
    public string Os { get; set; } = "";
    public uint V { get; set; }
}

sealed record PairNonce : Message
{
    public uint Devices { get; set; }
    public bool Headless { get; set; }
    public string Name { get; set; } = "";
    public string? Net { get; set; }
    public string Nonce { get; set; } = "";
    public string Os { get; set; } = "";
}

sealed record PairReveal : Message { public string Nonce { get; set; } = ""; public string? Proof { get; set; } }
sealed record PairPending : Message { public string? Proof { get; set; } }
sealed record PairConfirm : Message { public string? Net { get; set; } }
sealed record PairAbort : Message { public string Reason { get; set; } = ""; }
sealed record Bye : Message { public string Reason { get; set; } = ""; }

sealed record ClipMessage(ClipHeader Header) : Message;
sealed record Ack : Message { public string Device { get; set; } = ""; public string Id { get; set; } = ""; }

/// <summary>A place in a clip or a file.</summary>
abstract record At : Message { public string Id { get; set; } = ""; public ulong Offset { get; set; } }
sealed record ClipChunk : At;
sealed record Want : At;

sealed record Ping : Message { public ulong T { get; set; } }
sealed record Pong : Message { public ulong T { get; set; } }
sealed record RequestLatest : Message { public bool Any { get; set; } public ulong Since { get; set; } }
sealed record AskClip : Message { public string Command { get; set; } = ""; }

sealed record FileOffer : Message
{
    public string Id { get; set; } = "";
    public string Mime { get; set; } = "";
    public string Name { get; set; } = "";
    public ulong? Size { get; set; }
}

sealed record FileAccept : At;
sealed record FileChunk : At;
sealed record FileProgress : At;
sealed record FileEnd : Message { public string Id { get; set; } = ""; public string Sha256 { get; set; } = ""; public ulong Size { get; set; } }
sealed record FileDone : Message { public string Id { get; set; } = ""; }
sealed record FileCancel : Message { public string Id { get; set; } = ""; public string Reason { get; set; } = ""; }

sealed record NetSummary { public uint Count { get; set; } public string Digest { get; set; } = ""; public string Net { get; set; } = ""; }
sealed record NetState : Message { public List<NetSummary> Nets { get; set; } = []; }
sealed record NetStatement : Message { public string Sig { get; set; } = ""; }
sealed record NetDone : Message;
sealed record NetInvite : Message { public string Net { get; set; } = ""; }

sealed record Endpoint { public string Host { get; set; } = ""; public string Kind { get; set; } = ""; public ushort Port { get; set; } }

sealed record Peer
{
    public List<Endpoint> Endpoints { get; set; } = [];
    public string Key { get; set; } = "";
    public string Name { get; set; } = "";
    public string Os { get; set; } = "";
    public ulong Seen { get; set; }
}

sealed record Peers : Message { [JsonPropertyName("peers")] public List<Peer> List { get; set; } = []; }
sealed record ErrorMessage : Message { public string Code { get; set; } = ""; public string Message { get; set; } = ""; }

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase, DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    RespectNullableAnnotations = true, AllowDuplicateProperties = false)]
[JsonSerializable(typeof(Hello))]
[JsonSerializable(typeof(PairStart))]
[JsonSerializable(typeof(PairNonce))]
[JsonSerializable(typeof(PairReveal))]
[JsonSerializable(typeof(PairPending))]
[JsonSerializable(typeof(PairConfirm))]
[JsonSerializable(typeof(PairAbort))]
[JsonSerializable(typeof(Bye))]
[JsonSerializable(typeof(ClipHeader))]
[JsonSerializable(typeof(ClipChunk))]
[JsonSerializable(typeof(Ack))]
[JsonSerializable(typeof(Want))]
[JsonSerializable(typeof(Ping))]
[JsonSerializable(typeof(Pong))]
[JsonSerializable(typeof(RequestLatest))]
[JsonSerializable(typeof(AskClip))]
[JsonSerializable(typeof(FileOffer))]
[JsonSerializable(typeof(FileAccept))]
[JsonSerializable(typeof(FileChunk))]
[JsonSerializable(typeof(FileEnd))]
[JsonSerializable(typeof(FileProgress))]
[JsonSerializable(typeof(FileDone))]
[JsonSerializable(typeof(FileCancel))]
[JsonSerializable(typeof(NetState))]
[JsonSerializable(typeof(NetStatement))]
[JsonSerializable(typeof(NetDone))]
[JsonSerializable(typeof(Peers))]
[JsonSerializable(typeof(NetInvite))]
[JsonSerializable(typeof(ErrorMessage))]
sealed partial class WireJson : JsonSerializerContext;
