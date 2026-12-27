namespace Syncliko.Network;

// Clips and their order (§7).
public sealed partial class Node
{
    /// Who gets a clip of `net` from us directly.
    IEnumerable<Conn> Takers(Hash net, ClipHeader h) => AllUp.Where(c =>
    {
        var key = c.Peer.ToString();
        var wanted = h.Only is { } only ? only.Contains(key) : c.Hello.Mode == "auto" && RoleOf(net, c.Peer) == Role.Full;
        return wanted && c.Nets.Contains(net) && c.Hello.Mode != "paused" && key != h.Origin && !h.To.Contains(c.Peer.Short);
    });

    /// Sends the current clip to everybody who lacks it, or to one device. Returns to how many.
    int SendCurrent(Conn? one)
    {
        if (_held is not { } held || _mode == Mode.Paused) return 0;
        // They get it in a moment, so they count.
        var isWaiting = held.IsOwn && held.Clip.Header.Only is null && Clock.Running() < _holdUntil;
        var sent = new HashSet<Key>();
        foreach (var net in held.Nets)
        {
            var h = held.Clip.Header;
            if (one is not null) h = h with { To = [] };
            var takers = Takers(net, h).Where(c => (one is null || one == c) && !sent.Contains(c.Peer)).ToList();
            if (takers.Count == 0) continue;
            if (isWaiting) { sent.UnionWith(takers.Select(c => c.Peer)); continue; }
            var to = h.To.Append(_me.Short).Concat(takers.Select(c => c.Peer.Short));
            // Whoever is switched off here shouldn't get it from somebody else either.
            if (held.IsOwn) to = to.Concat(_store.Known.Where(k => k.Value.Off).Select(k => k.Key.Short));
            h = h with { Net = net.ToString(), To = to.Distinct().Order(StringComparer.Ordinal).ToList() };
            foreach (var c in takers) { c.Wire.SendClip(h, held.Clip.Content, held.At); sent.Add(c.Peer); }
        }
        return sent.Count;
    }

    void Reserve(LocalCopy c, string id)
    {
        (c.Id, c.At, c.Before, c.Held) = (id, Clock.Running(), _order.Current, _held);
        _order.Copied(c.Id, _me.ToString(), Clock.Wall(), c.At);
        // What was there before is out of date.
        _held = null;
    }

    void Release(LocalCopy c)
    {
        if (_order.StampOf(c.Id) is null) return;
        _order.TakeBack(c.Before);
        _held = (Held?)c.Held;
    }

    int Copied(Clip clip, IReadOnlyCollection<Key> only, LocalCopy? copy)
    {
        if (clip.Content.Length > Protocol.MaxClip) { if (copy is not null) Release(copy); return 0; }
        if (copy is null) Reserve(copy = new LocalCopy(), clip.Header.Id);
        // Something newer was copied here or came from elsewhere meanwhile.
        if (_order.StampOf(copy.Id) is not { } stamp) return 0;
        // Nobody gets it later either, but nothing older comes over it.
        if (_mode == Mode.Paused) return 0;
        var header = clip.Header with { Id = copy.Id, Origin = _me.ToString(), Only = only.Count == 0 ? null : only.Select(k => k.ToString()).ToList(), To = [], Stamp = stamp };
        Note(header.Id);
        Hold(new Held(clip with { Header = header }, MyNetworks.Select(n => n.Id).ToList(), copy.At, IsOwn: true));
        var sent = SendCurrent(null);
        if (only.Count > 0) Release(copy);
        Save();
        return sent;
    }

    void Hold(Held h) { Keep(h.Clip, h.Nets); _held = h; }
    void Keep(Clip c, List<Hash> nets) { _kept.Add((c, nets)); if (_kept.Count > 3) _kept.RemoveAt(0); }
    void Note(string id) { _seen.Add(id); if (_seen.Count > 128) _seen.RemoveAt(0); }
    void Raise(ulong stamp) { if (_held is { } h) _held = h with { Clip = h.Clip with { Header = h.Clip.Header with { Stamp = stamp } } }; }

    void GotClip(Conn c, ClipHeader h, ReadOnlyMemory<byte> content)
    {
        if (Hash.Parse(h.Net) is not { } net || !c.Nets.Contains(net)) return;
        if (_mode == Mode.Paused || h.Size > Protocol.MaxClip || h.Id.Length is 0 or > 64) return;
        var limited = RoleOf(net, c.Peer) != Role.Full;
        if (!limited)
        {
            if (!_order.Learn(h.Stamp)) { Drop(c); return; } // out of range
            TellOtherNetworks(net, h.Stamp);
        }
        if (_seen.Contains(h.Id) || h.Origin == _me.ToString())
        {
            if (!limited) _order.Raised(h.Id, h.Stamp);
            c.Wire.Send(new Ack { Device = _me.ToString(), Id = h.Id });
            return;
        }
        if (h.Only is { } only && !only.Contains(_me.ToString())) return;
        if (_fetch is { } f && f.Header.Id == h.Id)
        {
            if (f.From != c && !f.Others.Contains(c)) f.Others.Add(c);
            return;
        }
        // What a limited device claims about its place in the order counts for nothing.
        var stamp = limited ? 0 : h.Stamp;
        var now = Clock.Running();
        var at = Clock.Before(now, h.Age);
        if ((ulong)content.Length == h.Size) { Complete(c, h, content.ToArray(), at); return; }
        // A big one: only one device sends the content, and only the newest copy matters.
        if (content.Length > 0 || _fetch is { } old && old.Stamp >= stamp && now - old.Asked <= 30_000) return;
        _fetch = new Fetch(h, stamp, c, at);
        c.Wire.Send(new Want { Id = h.Id });
    }

    void GotChunk(Conn c, ClipChunk m)
    {
        if (_fetch is not { } f || f.Header.Id != m.Id || f.From != c) return;
        if (m.Offset != (ulong)f.Data.Length || (ulong)(f.Data.Length + m.Payload.Length) > f.Header.Size) { _fetch = null; return; }
        f.Data.Write(m.Payload.Span);
        f.Asked = Clock.Running();
        if ((ulong)f.Data.Length < f.Header.Size) return;
        _fetch = null;
        Complete(c, f.Header, f.Data.ToArray(), f.At);
    }

    void Complete(Conn c, ClipHeader h, byte[] content, long at)
    {
        if (ClipRules.Hex(Crypto.Sha256(content)) != h.Sha256) { c.Wire.Send(Message.Error("hashMismatch", h.Id)); return; }
        c.Wire.Send(new Ack { Device = _me.ToString(), Id = h.Id });
        var (net, now) = (Hash.Parse(h.Net)!.Value, Clock.Running());
        Note(h.Id);
        var clip = new Clip(h, content);
        // It may have been removed while a big one was on its way.
        if (RoleOf(net, c.Peer) is not { } role) return;
        if (role != Role.Full) { Emit(new Event.Offered(clip, NameOf(c.Peer))); return; }
        var from = Key.Parse(h.Origin) is { } k && Members().ContainsKey(k) ? k : c.Peer;
        // Not from a device that is switched off here, by whatever way it came.
        if (IsOff(from)) return;
        var age = Math.Max(now - at, 0);
        var apply = _order.Received(h.Stamp, h.Origin, h.Id, (ulong)age, now) && age < Protocol.FreshMs;
        Emit(new Event.Received(clip, NameOf(from), apply));
        if (!apply) return;
        Hold(new Held(clip, [net], at, IsOwn: false));
        // Limited devices don't pass anything on.
        if (h.Only is null && RoleOf(net, _me) == Role.Full) SendCurrent(null);
    }

    /// Whoever was sending a big clip can't go on: ask the next one that has it for the rest.
    void FetchElsewhere(Conn gone)
    {
        if (_fetch is not { } f) return;
        f.Others.RemoveAll(c => c == gone || !_conns.Contains(c));
        if (f.From != gone) return;
        if (f.Others.Count == 0) { _fetch = null; return; }
        f.From = f.Others[0];
        f.Others.RemoveAt(0);
        f.Asked = Clock.Running();
        f.From.Wire.Send(new Want { Id = f.Header.Id, Offset = (ulong)f.Data.Length });
    }

    void GiveContent(Conn c, Want w)
    {
        var (clip, nets) = _kept.Find(k => k.Clip.Header.Id == w.Id);
        // Only to those it is meant for. Our hello tells the id of the current copy to devices in other networks, too.
        if (clip is null || !nets.Any(n => c.Nets.Contains(n) && (clip.Header.Only is { } only ? only.Contains(c.Peer.ToString()) : RoleOf(n, c.Peer) == Role.Full)))
        {
            c.Wire.Send(Message.Error("gone", w.Id));
            return;
        }
        if (!c.Wants.Wait(0)) return;
        _ = Task.Run(async () =>
        {
            try
            {
                for (var at = w.Offset; at < (ulong)clip.Content.Length; at += Protocol.Chunk)
                    await c.Wire.Clips.WriteAsync(new ClipChunk
                    {
                        Id = w.Id, Offset = at, Payload = clip.Content.AsMemory((int)at, Math.Min(Protocol.Chunk, clip.Content.Length - (int)at)),
                    }).ConfigureAwait(false);
            }
            catch (System.Threading.Channels.ChannelClosedException) { } // the connection is gone
            finally { c.Wants.Release(); }
        });
    }

    /// Our current copy, if it's fresh and the device doesn't have it.
    void BringUpToDate(Conn c)
    {
        if (c.Phase != Phase.Up || _held is not { } held || held.Clip.Header.Only is not null) return;
        if (c.Hello.Current?.Id == held.Clip.Header.Id || Clock.Running() - held.At > Protocol.FreshMs) return;
        SendCurrent(c);
    }

    bool AskAll()
    {
        var some = AllUp.Where(c => !IsLimited(c.Peer)).ToList();
        _questioned.Clear();
        _questionedAt = Clock.Running();
        foreach (var c in some) { _questioned.Add(c.Peer); c.Wire.Send(new AskClip()); }
        return some.Count > 0;
    }

    /// Not before all have said no: another one may still give it. And only if we have asked.
    void Refused(Conn c, string why)
    {
        if (!_questioned.Remove(c.Peer) || _questioned.Count > 0 || Clock.Running() - _questionedAt > 70_000) return;
        // Their words would end up on a screen. These are the ones there are.
        Emit(new Event.Refused(why is "nothing copied yet" or "nothing copied in this network" or "nothing to give" or "paused" ? why : "declined"));
    }

    void GotQuestion(Conn c)
    {
        var now = Clock.Running();
        var isPrivate = _held?.Clip.Header.Only is { } only && !only.Contains(c.Peer.ToString());
        if (_mode == Mode.Paused || isPrivate) c.Wire.Send(Message.Error("rejected", isPrivate ? "nothing to give" : "paused"));
        else if (!IsLimited(c.Peer) || _givenUntil.TryGetValue(c.Peer, out var until) && now < until) GiveCurrent(c.Peer, true);
        // Whoever overlooked the question is asked again, but not all the time.
        else if (!_asked.TryGetValue(c.Peer, out var at) || now - at >= 60_000)
        {
            _asked[c.Peer] = now;
            Emit(new Event.Asked(c.Peer, NameOf(c.Peer)));
        }
    }

    void GiveCurrent(Key key, bool yes)
    {
        _asked.Remove(key);
        if (Up(key) is not { } c) return;
        void Refuse(string why) => c.Wire.Send(Message.Error("rejected", why));
        if (!yes) { Refuse("declined"); return; }
        if (_held is not { } held) { Refuse("nothing copied yet"); return; }
        if (!c.Nets.Any(held.Nets.Contains)) { Refuse("nothing copied in this network"); return; }
        var net = c.Nets.First(held.Nets.Contains);
        var header = held.Clip.Header with { Id = Crypto.B64(Crypto.Random(16)), Net = net.ToString(), Only = [key.ToString()], To = [] };
        // Asked for on purpose, so its age doesn't matter.
        c.Wire.SendClip(header, held.Clip.Content, Clock.Running());
        Keep(new Clip(header, held.Clip.Content), [net]);
    }
}
