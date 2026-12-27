namespace Syncliko.Network;

// Connections: one per device, dialling, hello (§6).
public sealed partial class Node
{
    bool IsQuiet => Clock.Running() < _quietUntil;
    bool IsNamed(Key key) => _store.Networks.Any(n => n.View.Knows(key));

    void Accepted(Secured s, bool overlay)
    {
        // Strangers share four places. Whoever the statements name has one of its own, so it can't be shut out.
        var strangers = _conns.Count(c => !c.Dialled && c.Phase is Phase.Called or Phase.Pairing && !IsNamed(c.Peer));
        var full = !IsNamed(s.Peer) && strangers >= 4 || _conns.Count(c => c.Peer == s.Peer) >= 8;
        if (_stop.IsCancellationRequested || s.Peer == _me || full) { s.Dispose(); return; }
        Open(s, dialled: false, overlay, Phase.Called);
    }

    Conn Open(Secured s, bool dialled, bool overlay, Phase phase)
    {
        Conn? c = null;
        var wire = new Wire(s, (m, raw) => Post(() =>
        {
            try { Incoming(c!, m, raw); }
            finally { c!.Wire.Handled(); }
        }), () => Post(() => Closed(c!)));
        c = new Conn(wire, s, dialled, overlay) { Phase = phase };
        _conns.Add(c);
        wire.Start();
        return c;
    }

    /// All addresses in one race, the likely ones first. Only the winner is used; `then` gets nothing if there was none.
    void Dial(Key? expected, List<Endpoint> places, Action<Secured?, Endpoint?> then) => Task.Run(async () =>
    {
        using var race = CancellationTokenSource.CreateLinkedTokenSource(_stop.Token);
        async Task<(Secured Secured, Endpoint Place)?> Try(Endpoint p, int i)
        {
            try
            {
                await Task.Delay(200 * i, race.Token).ConfigureAwait(false);
                return (await _tls.ConnectAsync(p.Host, p.Port, expected, race.Token).ConfigureAwait(false), p);
            }
            catch (Exception) { return null; } // nobody there, or not who we look for
        }
        var won = false;
        await foreach (var attempt in Task.WhenEach(places.Select(Try).ToList()).ConfigureAwait(false))
        {
            if (await attempt.ConfigureAwait(false) is not var (s, p)) continue;
            if (won || !Post(() => then(s, p))) s.Dispose();
            won = true;
            await race.CancelAsync().ConfigureAwait(false);
        }
        if (!won) Post(() => then(null, null));
    });

    void DialMember(Key key, List<Endpoint> places) => Dial(key, places, (s, e) =>
    {
        if (_calling.TryGetValue(key, out var d)) d.IsBusy = false;
        if (s is null) { Pause(key); return; }
        if (IsQuiet || Up(key) is not null) { s.Dispose(); return; }
        // The address that worked comes first next time.
        if (_store.Known.TryGetValue(key, out var k)) { k.Endpoints.Remove(e!); k.Endpoints.Insert(0, e!); }
        var promised = Promised(key);
        BeginComparing(s, e!, _store.Networks.Where(n => n.View.Knows(key) || n.Id == promised).Select(n => n.Id).ToList());
    });

    void DialFound(string instance, List<Hash> nets, List<Endpoint> places) => Dial(null, places, (s, e) =>
    {
        if (s is null) return;
        if (_found.TryGetValue(instance, out var f)) f.Key = s.Peer;
        if (IsQuiet || s.Peer == _me || Up(s.Peer) is not null) { s.Dispose(); return; }
        BeginComparing(s, e!, nets);
    });

    void BeginComparing(Secured s, Endpoint e, List<Hash> nets)
    {
        var c = Open(s, dialled: true, overlay: e.Kind == "overlay", Phase.Syncing);
        c.Nets = nets;
        Summarise(c);
    }

    void Discovered(Found f)
    {
        if (f.Instance == _instance || f.Port is <= 0 or > 65535) return;
        var isNew = !_found.TryGetValue(f.Instance, out var seen);
        if (seen is null) _found[f.Instance] = seen = new Seen(f);
        // The system repeats itself, sometimes with a part of the addresses only. That mustn't wake a device that said it sleeps.
        var isNews = isNew || seen.Found.Port != f.Port || !seen.Found.Text.OrderBy(t => t.Key, StringComparer.Ordinal).SequenceEqual(f.Text.OrderBy(t => t.Key, StringComparer.Ordinal)) || f.Addresses.Except(seen.Found.Addresses).Any();
        if (isNews) (seen.Found, seen.Tries) = (f, 0);
        var nets = MyNetworks.Select(n => n.Id).Where(n => f.Tags.Contains(Discovery.Tag(n, f.Instance))).ToList();
        var places = f.Addresses.Where(a => !Addresses.IsLinkLocal(a)).Select(a => Addresses.At(a, f.Port)).ToList();
        if (nets.Count == 0 || places.Count == 0) return;
        var now = Clock.Running();
        if (seen.Key is { } key)
        {
            var known = _store.Of(key).Endpoints;
            foreach (var p in places) if (!known.Contains(p)) known.Insert(0, p);
            if (known.Count > 8) known.RemoveRange(8, known.Count - 8);
            if (isNews && _calling.TryGetValue(key, out var d)) (d.IsAsleep, d.Wait, d.Next) = (false, 0, Math.Min(d.Next, now + 500));
        }
        else if (seen.Tried == 0 || now - seen.Tried > 5_000 && (isNews || seen.Tries < 5))
        {
            (seen.Tried, seen.Tries) = (now, seen.Tries + 1);
            DialFound(f.Instance, nets, places);
        }
    }

    void Incoming(Conn c, Message m, byte[] raw)
    {
        if (!_conns.Contains(c)) return;
        switch (m)
        {
            case PairConfirm when c.Phase != Phase.Pairing: return; // a second yes after everything is settled is harmless
            case PairStart or PairNonce or PairReveal or PairPending or PairConfirm or PairAbort: PairMessage(c, m, raw); return;
            case NetState s: Compare(c, s); return;
            case NetStatement s:
                if (Crypto.Unb64(s.Sig) is { } sig && Statement.Parse(s.Payload.ToArray(), sig) is { } statement) Got(c, statement);
                return;
            case NetDone: Done(c); return;
            case Hello h: Greeted(c, h); return;
            case Bye b:
                if (b.Reason == "sleep" && c.Phase == Phase.Up) CallingOf(c.Peer).IsAsleep = true;
                Drop(c);
                return;
            case ErrorMessage e when c.Phase != Phase.Up:
                // It never got our yes, so there's nothing to go back for.
                if (e.Code == "unauthorized" && Promised(c.Peer) is { } net)
                    ForgetPromise(c.Peer, net);
                if (e.Code == "busy" && _calling.TryGetValue(c.Peer, out var d)) d.Next = Clock.Running() + 5_000;
                Drop(c);
                return;
            case ErrorMessage { Code: "gone" }: FetchElsewhere(c); return;
            case ErrorMessage { Code: "rejected" } e: Refused(c, e.Message); return;
            case ErrorMessage or Pong: return;
        }
        if (c.Phase != Phase.Up) { Drop(c); return; } // not a member yet
        switch (m)
        {
            case Peers p: LearnAddresses(c, p); break;
            case ClipMessage x: GotClip(c, x.Header, x.Payload); break;
            case ClipChunk x: GotChunk(c, x); break;
            case Want w: GiveContent(c, w); break;
            case Ack a: Emit(new Event.Delivered(a.Id, NameOf(c.Peer))); break; // who it is, the connection says, not the message
            case RequestLatest: BringUpToDate(c); break;
            case AskClip: GotQuestion(c); break;
            case FileOffer or FileAccept or FileChunk or FileEnd or FileProgress or FileDone or FileCancel: FilesOf(c.Peer).Received(m, c.Wire, trusted: !IsLimited(c.Peer)); break;
        }
    }

    /// Otherwise we would call there for ever.
    void ForgetPromise(Key key, Hash net)
    {
        _store.Of(key).Promised = null;
        _store.Networks.RemoveAll(n => n.Id == net && !n.View.Knows(_me));
        Save();
        Fail(PairError.Lost);
    }

    void Drop(Conn c) { c.Wire.Close(); Closed(c); }

    void Closed(Conn c)
    {
        if (!_conns.Contains(c)) return;
        c.Wire.Close();
        if (c.Phase == Phase.Pairing) { PairingEnds(c, PairError.Lost, tell: false); return; }
        _conns.Remove(c);
        FetchElsewhere(c);
        _asked.Remove(c.Peer);
        if (c.Phase == Phase.Up) _lastContact = Math.Max(_lastContact, c.Wire.Heard);
        if (Up(c.Peer) is null) Refused(c, "declined");
        if (c.Phase != Phase.Up) { if (c.Dialled) Pause(c.Peer); return; }
        if (_store.Known.TryGetValue(c.Peer, out var k)) k.Seen = (ulong)Clock.Wall();
        if (Up(c.Peer) is not null) return;
        if (_files.TryGetValue(c.Peer, out var f)) f.Detached();
        Emit(new Event.Changed());
    }

    Calling CallingOf(Key key)
    {
        if (!_calling.TryGetValue(key, out var d)) _calling[key] = d = new Calling();
        return d;
    }

    /// Calls `key` again a little later each time.
    void Pause(Key key)
    {
        var d = CallingOf(key);
        d.IsBusy = false;
        if (d.Once) (d.Once, d.IsAsleep) = (false, true);
        d.Wait = Math.Clamp(d.Wait * 2, 1_000, 60_000);
        // 80 to 120 %, so that devices don't keep in step.
        d.Next = Math.Max(d.Next, Clock.Running() + d.Wait * Random.Shared.Next(80, 121) / 100);
    }

    // ---- hello, and one connection per device

    Hello MyHello() => new()
    {
        AppVersion = _options.Version, Current = _order.Now(Clock.Running()), DeviceName = MyName, Features = ["files"], Highest = _order.Highest,
        Mode = _mode switch { Mode.Auto => "auto", Mode.Ask => "ask", _ => "paused" }, Now = (ulong)Clock.Wall(), Os = _options.Os, ProtocolVersion = Protocol.Version, Run = _run, Seq = _calls,
    };

    /// Tells connected devices what changed about us, for instance a higher stamp.
    void GreetAgain(Conn? except)
    {
        var h = MyHello();
        foreach (var c in AllUp) if (c != except) c.Wire.Send(h);
    }

    void Greeted(Conn c, Hello h)
    {
        var limited = IsLimited(c.Peer);
        if (!limited && !(_order.Learn(h.Highest) && (h.Current is null || _order.Learn(h.Current.Stamp)))) { Drop(c); return; } // out of range
        if (c.Phase == Phase.Up)
        {
            var old = c.Hello;
            c.Hello = old with { Mode = h.Mode, Highest = Math.Max(old.Highest, h.Highest), DeviceName = h.DeviceName };
            _store.Of(c.Peer).Name = Statement.CleanName(h.DeviceName);
            if (!limited && h.Highest > old.Highest) PassOnHighest(c, h.Highest);
            if (old.Mode == h.Mode) return;
            Emit(new Event.Changed());
            if (h.Mode == "auto") BringUpToDate(c);
            return;
        }
        if (c.Phase != Phase.Greeting || h.ProtocolVersion != Protocol.Version) { Drop(c); return; }
        if (!c.Dialled)
        {
            // Two devices that call each other at the same time keep the call of the one with the greater key.
            if (_me.CompareTo(c.Peer) > 0 && _conns.Any(o => o != c && o.Peer == c.Peer && o.Dialled && o.Phase == Phase.Greeting))
            {
                c.Wire.Send(Message.Error("busy", "already calling you"));
                Drop(c);
                return;
            }
            if (!_called.TryGetValue(c.Peer, out var runs)) _called[c.Peer] = runs = [];
            var at = runs.FindIndex(r => r.Run == h.Run);
            if (at >= 0 && h.Seq <= runs[at].Seq) { Drop(c); return; } // an old call
            // Run A, then B, then A again: two machines with one key.
            if (at >= 0 && at != runs.Count - 1)
            {
                Emit(new Event.Cloned(NameOf(c.Peer)));
                Drop(c);
                return;
            }
            if (at >= 0) runs.RemoveAt(at);
            runs.Add((h.Run, h.Seq));
            if (runs.Count > 4) runs.RemoveAt(0);
            c.Wire.Send(MyHello());
        }
        foreach (var other in _conns.Where(o => o != c && o.Peer == c.Peer && o.Phase != Phase.Pairing).ToList()) Drop(other);
        Connected(c, h, limited);
    }

    void Connected(Conn c, Hello h, bool limited)
    {
        var now = Clock.Running();
        var skew = (long)Math.Min(h.Now, ClipRules.MaxStamp) - Clock.Wall();
        if (Math.Abs(skew) > 120_000) Emit(new Event.WrongClock(Statement.CleanName(h.DeviceName), skew));
        var k = _store.Of(c.Peer);
        (k.Name, k.Os, k.Seen) = (Statement.CleanName(h.DeviceName), Statement.CleanName(h.Os), (ulong)Clock.Wall());
        _calling.Remove(c.Peer);
        _lastContact = now;
        c.Phase = Phase.Up;
        c.Hello = h;
        var theirs = limited ? null : h.Current;
        if (theirs is not null && _held is { } held)
        {
            _order.Raised(theirs.Id, theirs.Stamp);
            if (held.Clip.Header.Id == theirs.Id && theirs.Stamp is var s && s > held.Clip.Header.Stamp && s <= ClipRules.MaxStamp) Raise(s);
        }
        var raised = _order.Settle(theirs, now);
        if (raised is { } stamp)
        {
            Raise(stamp);
            GreetAgain(null);
        }
        else if (!limited) PassOnHighest(c, h.Highest);
        Save();
        ShareAddresses(c);
        Introduce(c.Peer);
        BringUpToDate(c);
        if (_files.TryGetValue(c.Peer, out var f)) f.Attached(c.Wire);
        Emit(new Event.Changed());
    }

    void PassOnHighest(Conn from, ulong highest)
    {
        if (AllUp.Any(c => c != from && c.Hello.Highest < highest)) GreetAgain(from);
        foreach (var c in AllUp) if (c.Hello.Highest < highest) c.Hello = c.Hello with { Highest = highest };
    }

    /// Devices that share only other networks with us don't get the clip, but copies made there must beat it here.
    void TellOtherNetworks(Hash net, ulong stamp)
    {
        foreach (var c in AllUp)
        {
            if (c.Hello.Highest >= stamp) continue;
            c.Hello = c.Hello with { Highest = stamp };
            if (!c.Nets.Contains(net)) c.Wire.Send(MyHello());
        }
    }

    // ---- addresses

    void ShareAddresses(Conn? only, Conn? except = null)
    {
        var mine = new Peer { Endpoints = _addresses.Select(a => Addresses.At(a, Port)).ToList(), Key = _me.ToString(), Name = MyName, Os = _options.Os, Seen = (ulong)Clock.Wall() };
        foreach (var c in AllUp)
        {
            if (only is not null && only != c || c == except) continue;
            var peers = new List<Peer> { mine };
            if (!IsLimited(c.Peer) && !IsLimited(_me))
                foreach (var key in c.Nets.SelectMany(n => Net(n)?.View.Members.Keys ?? []).Distinct())
                    if (key != c.Peer && key != _me && _store.Known.TryGetValue(key, out var k) && k.Endpoints.Count > 0)
                        peers.Add(new Peer { Endpoints = [.. k.Endpoints], Key = key.ToString(), Name = k.Name, Os = k.Os, Seen = k.Seen });
            foreach (var some in peers.Chunk(16)) c.Wire.Send(new Peers { List = [.. some] });
        }
    }

    /// Tells the others where a device is that has just connected. They got our list before it was on it, and without Bonjour they have
    /// nobody else to ask.
    void Introduce(Key peer)
    {
        if (IsLimited(_me) || !_store.Known.TryGetValue(peer, out var k) || k.Endpoints.Count == 0) return;
        var card = new Peer { Endpoints = [.. k.Endpoints], Key = peer.ToString(), Name = k.Name, Os = k.Os, Seen = k.Seen };
        foreach (var c in AllUp)
            if (c.Peer != peer && !IsLimited(c.Peer) && c.Nets.Any(n => RoleOf(n, peer) is not null)) c.Wire.Send(new Peers { List = [card] });
    }

    void LearnAddresses(Conn c, Peers m)
    {
        var isFirst = false;
        var (members, limited) = (Members(), IsLimited(c.Peer));
        foreach (var p in m.List.Take(64))
        {
            if (Key.Parse(p.Key) is not { } key || key == _me || !members.ContainsKey(key)) continue;
            // A limited device speaks only for itself.
            if (limited && key != c.Peer) continue;
            var k = _store.Of(key);
            // A device knows best about itself; others only fill in what is newer.
            if (key != c.Peer && k.Endpoints.Count > 0 && k.Seen >= p.Seen) continue;
            if (key == c.Peer && _calling.TryGetValue(key, out var d)) d.IsAsleep = false;
            var knew = k.Endpoints.Count > 0;
            k.Endpoints = p.Endpoints.Where(e => e.Port != 0 && Addresses.IsHost(e.Host)).Take(8)
                .Select(e => e with { Kind = e.Kind == "overlay" ? "overlay" : "lan" }).Concat(k.Endpoints).Distinct().Take(8).ToList();
            isFirst |= !knew && k.Endpoints.Count > 0;
            if (k.Name.Length == 0) k.Name = Statement.CleanName(p.Name);
        }
        Save();
        // Those who connected a moment ago got our list without it. Only the first time, so it comes to an end.
        if (isFirst) ShareAddresses(null, c);
    }

    // ---- time

    void Woke()
    {
        var now = Clock.Running();
        _quietUntil = 0;
        foreach (var d in _calling.Values)
        {
            // Two that slept would otherwise wait for each other.
            if (d.IsAsleep) (d.IsAsleep, d.Once) = (false, true);
            (d.Next, d.Wait, d.IsBusy) = (now, 0, false);
        }
        // Dead connections look alive after sleeping.
        foreach (var c in AllUp)
        {
            if (c.Probe == 0) c.Probe = now;
            c.Wire.Send(new Ping { T = (ulong)Clock.Wall() });
        }
        var last = AllUp.Select(c => c.Wire.Heard).Append(_lastContact).Max();
        if (last != 0 && now - last > 3_600_000) _holdUntil = now + 3_000;
    }

    void Tick(long now)
    {
        if (_window is { } w && now > w.Until)
        {
            if (_pairing is { } p) PairingEnds(p, PairError.Expired, tell: true);
            CloseWindow();
        }
        foreach (var c in _conns.ToList())
        {
            if (!_conns.Contains(c)) continue;
            var (heard, open) = (c.Wire.Heard, now - c.Opened);
            switch (c.Phase)
            {
                case Phase.Up:
                    var probed = c.Probe != 0 && now - c.Probe > 3_000;
                    if (now - heard > 120_000 || probed && heard < c.Probe) { Drop(c); break; }
                    if (probed) c.Probe = 0;
                    if (now - c.Pinged < 45_000) break;
                    c.Pinged = now;
                    c.Wire.Send(new Ping { T = (ulong)Clock.Wall() });
                    break;
                case Phase.Pairing:
                    if (c.Pairing!.IsReady ? open > 300_000 : open > 15_000) PairingEnds(c, c.Pairing.IsReady ? PairError.Expired : PairError.Lost, tell: true);
                    break;
                default:
                    if (open > 15_000) Drop(c);
                    break;
            }
        }
        if (_holdUntil != 0 && now >= _holdUntil)
        {
            _holdUntil = 0;
            if (_held is { } h && now - h.At < Protocol.FreshMs) SendCurrent(null);
        }
        if (_fetch is { } f && now - f.Asked > 60_000) _fetch = null;
        if (now - _addressesChecked >= 5_000)
        {
            _addressesChecked = now;
            var addresses = Addresses.Mine();
            if (!addresses.SequenceEqual(_addresses))
            {
                _addresses = addresses;
                ShareAddresses(null);
                Announce();
                foreach (var d in _calling.Values) (d.Next, d.Wait) = (now, 0);
            }
        }
        if (IsQuiet) return;
        // Call everybody who isn't here.
        foreach (var key in Members().Keys.Union(_store.Known.Where(k => k.Value.Promised is not null).Select(k => k.Key)).ToList())
        {
            if (key == _me || IsOff(key) || _conns.Any(c => c.Peer == key) || !_store.Known.TryGetValue(key, out var k) || k.Endpoints.Count == 0) continue;
            // The one with the greater key calls at once, the other gives it two seconds.
            if (!_calling.TryGetValue(key, out var d)) _calling[key] = d = new Calling { Next = _me.CompareTo(key) > 0 ? now : now + 2_000 };
            if (d.IsBusy || d.IsAsleep || now < d.Next) continue;
            d.IsBusy = true;
            DialMember(key, [.. k.Endpoints]);
        }
    }
}
