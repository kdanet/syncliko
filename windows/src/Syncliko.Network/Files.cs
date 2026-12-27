using System.Security.Cryptography;
using System.Text;
using System.Threading.Channels;

namespace Syncliko.Network;

public enum FileState
{
    Waiting,
    /// <summary>From a limited device: needs an OK, see <see cref="Node.AllowFile"/>.</summary>
    Asking,
    Moving, Done, Failed,
}

/// <summary>A file on its way. `Path` is what is sent or where a received one ended up, `Error` why one failed.</summary>
public sealed record Transfer(string Id, Key Peer, string Name, long? Size, long Bytes, bool Sending, FileState State, string? Path = null, string? Error = null)
{
    /// <summary>The name of the other device.</summary>
    public string PeerName { get; init; } = "";
    /// <summary>When it was like this, wall clock in ms.</summary>
    public long At { get; init; }
}

/// <summary>A failure to tell the user in these words.</summary>
sealed class FileException(string message) : Exception(message);

/// <summary>The files to and from one device (v1 §7): one task per file, so that slow disks hold up nothing else. They outlive its connections.
/// Used only by the node's own loop; the tasks answer through `report`.</summary>
sealed class Files(Key peer, string folder, Action<Transfer> report, Action<string>? arrived = null)
{
    const long Window = 2 * 1_048_576;
    /// What may wait for the disk. The sender keeps to the window, and a second one may come with a new connection.
    const long MostWaiting = 4 * Window;
    /// Offers that wait for the user. An honest device offers one at a time.
    const int MostHeld = 16;

    sealed class Outgoing(Transfer transfer, string path)
    {
        public Transfer Transfer { get; } = transfer;
        public string Path { get; } = path;
        /// What the other side says about it, for the task.
        public Channel<Message>? Answers;
        /// True when it has reported an end, false when the connection broke.
        public Task<bool>? Task;
        public bool IsBusy => Answers is not null && Task is { } t && (!t.IsCompletedSuccessfully || t.Result);
        public void Stop() { Answers?.Writer.TryComplete(); (Answers, Task) = (null, null); }
    }

    /// An offer with the connection to answer on, a message, or neither: cancelled here.
    readonly record struct ToReceiver(Wire? Offer, Message? Message);

    sealed class Arriving
    {
        public readonly Channel<ToReceiver> Queue = Channel.CreateUnbounded<ToReceiver>(new() { SingleReader = true });
        public Task Task = Task.CompletedTask;
        long _waiting;

        public bool Put(ToReceiver m)
        {
            if (Interlocked.Add(ref _waiting, Weight(m)) <= MostWaiting) return Queue.Writer.TryWrite(m);
            Queue.Writer.TryWrite(new ToReceiver(null, new FileCancel { Reason = "failed" })); // it sends too much at once
            Queue.Writer.TryComplete();
            return false;
        }

        public async Task<ToReceiver> Next(CancellationToken stop)
        {
            var m = await Queue.Reader.ReadAsync(stop).ConfigureAwait(false);
            Interlocked.Add(ref _waiting, -Weight(m));
            return m;
        }

        static long Weight(ToReceiver m) => 1_024 + (m.Message?.Payload.Length ?? 0);
    }

    readonly List<Outgoing> _queue = [];
    readonly Dictionary<string, Arriving> _incoming = [];
    readonly Dictionary<string, FileOffer> _held = [];
    /// Allowed while the sender was away: they begin when it offers them again.
    readonly List<string> _allowed = [];
    readonly List<string> _finished = [];
    /// Given up here, maybe while the sender was away: it will offer them again.
    readonly List<string> _refused = [];

    /// <summary>What the other side gives as a reason is shown here, so it can't be just anything.</summary>
    static string Reason(string said) => said is "cancelled" or "noSpace" ? said : "failed";

    static void Remember(List<string> ids, string id) { ids.Add(id); if (ids.Count > 64) ids.RemoveAt(0); }

    public void Send(string id, string path, string name, string shown, long? size, Wire? wire)
    {
        var transfer = new Transfer(id, peer, name, size, 0, true, FileState.Waiting, shown);
        report(transfer);
        _queue.Add(new Outgoing(transfer, path));
        Next(wire);
    }

    /// Offers the first file in the queue, unless one is on its way.
    void Next(Wire? wire)
    {
        if (wire is null || _queue.Count == 0 || _queue[0].IsBusy) return;
        var s = _queue[0];
        // There is one confirmation per piece in the window, so this is plenty.
        var answers = s.Answers = Channel.CreateBounded<Message>(256);
        wire.Send(new FileOffer { Id = s.Transfer.Id, Mime = "application/octet-stream", Name = s.Transfer.Name, Size = (ulong?)s.Transfer.Size });
        s.Task = Task.Run(() => Send(s.Transfer, s.Path, answers.Reader, wire));
    }

    public void Attached(Wire wire) { Detached(); Next(wire); }
    public void Detached() { foreach (var s in _queue) s.Stop(); }

    /// <summary>A transfer ended, as its task reports. The next one may go.</summary>
    public void Ended(Transfer t, Wire? wire)
    {
        if (t.Sending)
        {
            foreach (var s in _queue.Where(s => s.Transfer.Id == t.Id)) s.Stop();
            _queue.RemoveAll(s => s.Transfer.Id == t.Id);
            Next(wire);
            return;
        }
        _incoming.Remove(t.Id);
        if (t.State == FileState.Done) Remember(_finished, t.Id);
        // The connection may have changed at the last moment, and the sender offered the file again to a task that was done.
        wire?.Send(t.State == FileState.Done ? new FileDone { Id = t.Id } : new FileCancel { Id = t.Id, Reason = "failed" });
    }

    public void Cancel(string id, Wire? wire)
    {
        var stopped = false;
        if (_held.Remove(id, out var o))
        {
            _allowed.Remove(id);
            report(Of(o) with { State = FileState.Failed, Error = "cancelled" });
            stopped = true;
        }
        if (stopped || _incoming.ContainsKey(id)) Remember(_refused, id);
        if (_queue.Find(s => s.Transfer.Id == id) is { } s)
        {
            _queue.Remove(s);
            s.Stop();
            report(s.Transfer with { State = FileState.Failed, Error = "cancelled" });
            stopped = true;
        }
        if (_incoming.Remove(id, out var r)) { r.Put(default); stopped = true; }
        if (!stopped || wire is null) return;
        wire.Send(new FileCancel { Id = id, Reason = "cancelled" });
        Next(wire);
    }

    /// <summary>When the device is no longer one of ours.</summary>
    public void Drop()
    {
        foreach (var s in _queue)
        {
            s.Stop();
            report(s.Transfer with { State = FileState.Failed, Error = "the device was removed" });
        }
        _queue.Clear();
        foreach (var o in _held.Values) report(Of(o) with { State = FileState.Failed, Error = "the device was removed" });
        _held.Clear();
        foreach (var r in _incoming.Values) r.Put(default);
    }

    /// <summary>When the program stops, after the connections are closed: the senders will offer their files again. Done when no half files are left.</summary>
    public Task Stop()
    {
        Detached();
        foreach (var r in _incoming.Values) r.Put(default);
        return Task.WhenAll(_incoming.Values.Select(r => r.Task));
    }

    /// <param name="trusted">Files may come without asking.</param>
    public void Received(Message m, Wire wire, bool trusted)
    {
        switch (m)
        {
            case FileOffer o:
                if (_finished.Contains(o.Id)) wire.Send(new FileDone { Id = o.Id });
                else if (_refused.Contains(o.Id)) wire.Send(new FileCancel { Id = o.Id, Reason = "cancelled" });
                else if (o.Id.Length > 64 || _incoming.Count >= 4 && !_incoming.ContainsKey(o.Id)) wire.Send(new FileCancel { Id = o.Id, Reason = "failed" });
                else if (trusted || _incoming.ContainsKey(o.Id) || _allowed.Remove(o.Id)) { _held.Remove(o.Id); Accept(o, wire); }
                else if (_held.Count >= MostHeld && !_held.ContainsKey(o.Id)) wire.Send(new FileCancel { Id = o.Id, Reason = "failed" });
                else
                {
                    report(Of(o) with { State = FileState.Asking });
                    _held[o.Id] = o;
                }
                break;
            case FileAccept or FileProgress: ToSender(((At)m).Id, m); break;
            case FileDone d: ToSender(d.Id, m); break;
            case FileCancel c:
                if (!ToSender(c.Id, m) && !ToTask(c.Id, m) && _held.Remove(c.Id, out var held))
                {
                    _allowed.Remove(c.Id);
                    report(Of(held) with { State = FileState.Failed, Error = Reason(c.Reason) });
                }
                break;
            case FileChunk c: ToTask(c.Id, m); break;
            case FileEnd e: ToTask(e.Id, m); break;
        }
    }

    bool ToSender(string id, Message m) => _queue.Find(s => s.Transfer.Id == id)?.Answers?.Writer.TryWrite(m) ?? false;
    bool ToTask(string id, Message m) => _incoming.TryGetValue(id, out var r) && r.Put(new ToReceiver(null, m));

    Transfer Of(FileOffer o) => new(o.Id, peer, SafeName(o.Name), o.Size is { } s ? (long)Math.Min(s, long.MaxValue) : null, 0, false, FileState.Moving);

    public void Allow(string id, Wire? wire)
    {
        if (!_held.TryGetValue(id, out var o)) return;
        if (wire is not null) { _held.Remove(id); Accept(o, wire); return; }
        // The sender is away for a moment and will offer it again.
        if (_allowed.Contains(id)) return;
        _allowed.Add(id);
        report(Of(o) with { State = FileState.Waiting });
    }

    void Accept(FileOffer o, Wire wire)
    {
        if (!_incoming.TryGetValue(o.Id, out var r))
        {
            var made = _incoming[o.Id] = r = new Arriving();
            r.Task = Task.Run(() => Receive(Of(o), made));
        }
        r.Put(new ToReceiver(wire, null));
    }

    // ---- the tasks

    /// False: broken off without an end, to be offered again on the next connection.
    async Task<bool> Send(Transfer t, string path, ChannelReader<Message> answers, Wire wire)
    {
        try
        {
            ulong start;
            while (true)
            {
                var m = await answers.ReadAsync().ConfigureAwait(false);
                if (m is FileAccept a) { start = a.Offset; break; }
                if (m is FileDone) { report(t with { Bytes = t.Size ?? 0, State = FileState.Done }); return true; }
                if (m is FileCancel c) throw new FileException(Reason(c.Reason));
            }
            await using var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, FileOptions.Asynchronous | FileOptions.SequentialScan);
            if (start > (ulong)f.Length) throw new FileException("failed");
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var buffer = new byte[Protocol.Chunk];
            long offset = 0;
            while (offset < (long)start)
            {
                var n = await f.ReadAsync(buffer.AsMemory(0, (int)Math.Min(buffer.Length, (long)start - offset))).ConfigureAwait(false);
                if (n == 0) throw new FileException("the file changed");
                hash.AppendData(buffer, 0, n);
                offset += n;
            }
            var confirmed = offset;
            t = t with { State = FileState.Moving, Bytes = offset };
            report(t);
            var ended = false;
            while (true)
            {
                while (!ended && offset - confirmed < Window)
                {
                    var n = await f.ReadAsync(buffer).ConfigureAwait(false);
                    Message m;
                    if (n == 0) { ended = true; m = new FileEnd { Id = t.Id, Sha256 = Convert.ToHexStringLower(hash.GetHashAndReset()), Size = (ulong)offset }; }
                    else
                    {
                        hash.AppendData(buffer, 0, n);
                        m = new FileChunk { Id = t.Id, Offset = (ulong)offset, Payload = buffer.AsSpan(0, n).ToArray() };
                        offset += n;
                    }
                    await wire.Files.WriteAsync(m).ConfigureAwait(false);
                }
                switch (await answers.ReadAsync().ConfigureAwait(false))
                {
                    case FileProgress p: confirmed = Math.Clamp((long)Math.Min(p.Offset, long.MaxValue), confirmed, offset); t = t with { Bytes = confirmed }; report(t); break;
                    case FileDone: report(t with { Bytes = t.Size ?? t.Bytes, State = FileState.Done }); return true;
                    case FileCancel c: throw new FileException(Reason(c.Reason));
                }
            }
        }
        catch (ChannelClosedException) { return false; } // disconnected, or cancelled here
        catch (Exception e) // whatever it is, the next file mustn't wait for this one for ever
        {
            wire.Send(new FileCancel { Id = t.Id, Reason = "failed" });
            report(t with { State = FileState.Failed, Error = e.Message });
            return true;
        }
    }

    async Task Receive(Transfer t, Arriving queue)
    {
        // Not under a name the other side chose.
        var temporary = Path.Combine(folder, ".syncliko-" + Crypto.Sha256(Encoding.UTF8.GetBytes(peer + t.Id)).ToString()[..16].ToLowerInvariant());
        Wire? wire = null;
        FileStream? f = null;
        try
        {
            Directory.CreateDirectory(folder);
            f = new FileStream(temporary, FileMode.Create, FileAccess.Write, FileShare.None, 1, FileOptions.Asynchronous);
            using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            while (true)
            {
                // A sender that doesn't come back within a day has given up.
                using var day = new CancellationTokenSource(TimeSpan.FromDays(1));
                var (offer, m) = await queue.Next(day.Token).ConfigureAwait(false);
                switch (m)
                {
                    case null when offer is null: throw new FileException("cancelled");
                    case null:
                        wire = offer;
                        offer!.Send(new FileAccept { Id = t.Id, Offset = (ulong)t.Bytes });
                        report(t);
                        break;
                    case FileChunk c:
                        // A piece from before a reconnect; what's missing comes again.
                        if (c.Offset != (ulong)t.Bytes) break;
                        if (t.Bytes + c.Payload.Length > t.Size) throw new FileException("failed");
                        await f.WriteAsync(c.Payload).ConfigureAwait(false);
                        hash.AppendData(c.Payload.Span);
                        t = t with { Bytes = t.Bytes + c.Payload.Length };
                        wire?.Send(new FileProgress { Id = t.Id, Offset = (ulong)t.Bytes });
                        report(t);
                        break;
                    case FileEnd e:
                        f.Flush(flushToDisk: true);
                        if (e.Size != (ulong)t.Bytes || e.Sha256 != Convert.ToHexStringLower(hash.GetHashAndReset())) throw new FileException("the file arrived damaged");
                        await f.DisposeAsync().ConfigureAwait(false);
                        arrived?.Invoke(temporary);
                        var place = Place(temporary, folder, t.Name);
                        wire?.Send(new FileDone { Id = t.Id });
                        report(t with { State = FileState.Done, Path = place });
                        return;
                    case FileCancel c: throw new FileException(Reason(c.Reason));
                }
            }
        }
        catch (Exception e)
        {
            if (f is not null)
            {
                await f.DisposeAsync().ConfigureAwait(false);
                try { File.Delete(temporary); } catch (Exception x) when (x is IOException or UnauthorizedAccessException) { }
            }
            // If this failed before the offer was even looked at, for instance for want of a folder, Ended tells the sender.
            wire?.Send(new FileCancel { Id = t.Id, Reason = IsDiskFull(e) ? "noSpace" : "failed" });
            report(t with { State = FileState.Failed, Error = e is OperationCanceledException ? "interrupted" : e.Message });
        }
    }

    /// Windows: ERROR_HANDLE_DISK_FULL and ERROR_DISK_FULL. Elsewhere: ENOSPC.
    static bool IsDiskFull(Exception e) => e is IOException && (OperatingSystem.IsWindows() ? (e.HResult & 0xffff) is 39 or 112 : e.HResult == 28);

    /// Moves a finished file to its place as "name 2.ext" if the name is taken, never over another one.
    static string Place(string temporary, string folder, string name)
    {
        var dot = name.LastIndexOf('.');
        var (stem, ext) = dot > 0 ? (name[..dot], name[dot..]) : (name, "");
        for (var n = 1; ; n++)
        {
            var to = Path.Combine(folder, n == 1 ? name : $"{stem} {n}{ext}");
            if (Path.Exists(to)) continue;
            try { File.Move(temporary, to, overwrite: false); return to; }
            catch (IOException) when (Path.Exists(to)) { } // taken just now
        }
    }

    static readonly string[] Reserved = ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"];

    /// <summary>A name from another device as a file name here: no path, nothing a system would act on.</summary>
    public static string SafeName(string name)
    {
        var clean = new StringBuilder();
        foreach (var r in name.EnumerateRunes()) clean.Append(Rune.IsControl(r) || r.IsBmp && @"/\<>:""|?*".Contains((char)r.Value) ? "_" : r.ToString());
        var s = clean.ToString().TrimStart('.', ' ').TrimEnd('.', ' ');
        if (Encoding.UTF8.GetByteCount(s) > 200)
        {
            var dot = s.LastIndexOf('.');
            var ext = dot > 0 && Encoding.UTF8.GetByteCount(s.AsSpan(dot + 1)) <= 20 ? s[dot..] : "";
            var stem = s[..^ext.Length].EnumerateRunes().ToList();
            var bytes = stem.Sum(r => r.Utf8SequenceLength) + Encoding.UTF8.GetByteCount(ext);
            while (bytes > 200) { bytes -= stem[^1].Utf8SequenceLength; stem.RemoveAt(stem.Count - 1); }
            s = (string.Concat(stem) + ext).TrimEnd('.', ' ');
        }
        // Windows takes these for devices whatever follows a dot, and COM¹ for COM1.
        var first = s.Split('.')[0].TrimEnd(' ').ToUpperInvariant();
        var device = Reserved.Contains(first) || first.Length == 4 && (first.StartsWith("COM", StringComparison.Ordinal) || first.StartsWith("LPT", StringComparison.Ordinal)) && "0123456789¹²³".Contains(first[3]);
        return s.Length == 0 ? "file" : device ? "_" + s : s;
    }
}
