namespace Syncliko.Network;

public sealed partial class Node
{
    Card MyCard(Key peer)
    {
        // The network we can add to: one we are full in.
        var net = _store.Networks.Find(n => n.View.RoleOf(_me) == Role.Full);
        return new Card(MyName, _options.Os, _options.Headless, net?.Id, (uint)(net?.View.Members.Keys.Count(k => k != peer) ?? 1)); // one that is paired once more isn't counted twice
    }

    (Invite?, PairError?) OpenWindow(bool compare)
    {
        if (_pairing is not null) return (null, PairError.Busy);
        var invite = Invite.New(_me, Port, _addresses.Take(6).Select(a => a.ToString()).ToList());
        _window = new PairingWindow(compare ? How.Compare : How.Invite, invite, Clock.Running() + (compare ? 2 : 5) * 60_000);
        Announce();
        return (invite, null);
    }

    void CloseWindow() { _window = null; Announce(); }

    void CloseWindow(byte[]? token)
    {
        // Somebody who hangs up late must not close a window opened since.
        if (token is not null && _window?.Invite.Token.AsSpan().SequenceEqual(token) != true) return;
        if (token is null) { GiveUpJoining(); return; }
        _window = null;
        if (_pairing is { Dialled: false } p) PairingEnds(p, PairError.Declined, tell: true);
        Announce();
    }

    void GiveUpJoining()
    {
        _attempt++;
        if (_conns.Find(c => c.Dialled && c.Phase == Phase.Pairing) is { } c) PairingEnds(c, PairError.Declined, tell: true);
        else if (_joining)
        {
            _joining = false;
            Fail(PairError.Declined);
        }
    }

    IReadOnlyList<NearbyDevice> Nearby() =>
        _found.Values.Where(s => s.Found is { Key: not null, Pairing: not null }).Select(s => new NearbyDevice(s.Found.Key!.Value, Statement.CleanName(s.Found.Pairing!))).DistinctBy(d => d.Key).ToList();

    void Fail(PairError why) => Emit(new Event.PairingFailed(why));

    void JoinWith(string text)
    {
        if (_pairing is not null || _joining) Fail(PairError.Busy);
        else if (Invite.Parse(text) is not { } i || i.Key == _me) Fail(PairError.BadInvite);
        else Call(How.Invite, i.Token, i.Key, i.Hosts.Select(h => new Endpoint { Host = h, Kind = "lan", Port = (ushort)i.Port }).ToList());
    }

    void JoinNearby(Key key)
    {
        if (_pairing is not null || _joining) Fail(PairError.Busy);
        else if (_found.Values.FirstOrDefault(s => s.Found.Key == key)?.Found is not { } f) Fail(PairError.Unreachable);
        else Call(How.Compare, null, key, f.Addresses.Select(a => Addresses.At(a, f.Port)).ToList());
    }

    void Call(How how, byte[]? token, Key key, List<Endpoint> places)
    {
        _joining = true;
        var attempt = ++_attempt;
        Dial(key, places, (s, e) =>
        {
            if (attempt != _attempt) { s?.Dispose(); return; }
            if (s is null || IsQuiet)
            {
                s?.Dispose();
                _joining = false;
                Fail(PairError.Unreachable);
                return;
            }
            var pairing = new Pairing(how, _me, key, token, MyCard(key));
            var known = _store.Of(key).Endpoints;
            if (!known.Contains(e!)) known.Insert(0, e!);
            var c = Open(s, dialled: true, overlay: e!.Kind == "overlay", Phase.Pairing);
            c.Pairing = pairing;
            c.Wire.Send(pairing.First);
        });
    }

    /// `tell`: the other side doesn't know yet.
    void PairingEnds(Conn c, PairError why, bool tell)
    {
        if (_pairing == c || c.Dialled) Fail(why);
        if (_pairing == c)
        {
            _pairing = null;
            if (_started is { } net)
            {
                _started = null;
                _store.Networks.RemoveAll(n => n.Id == net);
                Save();
            }
            if (_window?.IsUsed == true) CloseWindow();
        }
        // A stranger who fails here has nothing to do with our own attempt elsewhere.
        if (c.Dialled) _joining = false;
        if (tell) c.Wire.Send(new PairAbort { Reason = why.Code() });
        c.Wire.Close();
        _conns.Remove(c);
    }

    void PairMessage(Conn c, Message m, byte[] raw)
    {
        // An open window, and the first message.
        if (m is PairStart start && c.Phase == Phase.Called)
        {
            if (_window is not { IsUsed: false } w || Clock.Running() >= w.Until) { PairingEnds(c, PairError.Expired, tell: true); return; }
            if (_pairing is not null && w.How == How.Compare) { PairingEnds(c, PairError.Busy, tell: true); return; }
            try { c.Pairing = new Pairing(w.How, _me, c.Peer, w.How == How.Invite ? w.Invite.Token : null, MyCard(c.Peer), start, raw); }
            catch (PairingException e) { PairingEnds(c, e.Error, tell: true); return; }
            c.Phase = Phase.Pairing;
            c.Wire.Send(c.Pairing.First);
            return;
        }
        if (c.Phase != Phase.Pairing || c.Pairing is not { } p) { Drop(c); return; }
        try
        {
            switch (m)
            {
                case PairNonce n: c.Wire.Send(p.Nonce(n, raw)); return;
                case PairReveal r: c.Wire.Send(p.Reveal(r)); break;
                case PairPending x: p.Pending(x); break;
                case PairAbort a: PairingEnds(c, PairErrors.FromCode(a.Reason), tell: false); return;
                case PairConfirm y when p.IsReady:
                    if (!p.Adds && p.Other.Net is null) p.Other = p.Other with { Net = Hash.Parse(y.Net) };
                    p.HeardYes = true;
                    TryFinish(c);
                    return;
                default: throw new PairingException(PairError.Suspicious);
            }
        }
        catch (PairingException e) { PairingEnds(c, e.Error, tell: true); return; }

        // Only when the inviting side has asked its user does the joining one show the digits.
        if (_pairing == c) return;
        if (_pairing is { } other)
        {
            // Somebody else holds the same code: neither can be trusted.
            PairingEnds(other, PairError.Suspicious, tell: true);
            PairingEnds(c, PairError.Suspicious, tell: true);
            return;
        }
        _pairing = c;
        if (!p.IsJoiner)
        {
            _window?.IsUsed = true;
            Announce();
        }
        // The other one may be a Mac that brings old phones along, or one that is in our network already.
        var isIn = p.Mine.Net is not null && p.Mine.Net == p.Other.Net;
        var devices = p.Mine.Devices + (isIn ? 1 : Math.Clamp(p.Other.Devices, 1, DeviceNetwork.MaxStatements));
        Emit(new Event.Compare(p.Digits, Statement.CleanName(p.Other.Name), Statement.CleanName(p.Other.Os), (int)devices, p.Adds, p.Adds ? p.Other.Headless : p.Mine.Headless));
    }

    void Answered(bool yes, bool? limited)
    {
        if (_pairing is not { Pairing: { } p } c) return;
        if (!yes) { PairingEnds(c, PairError.Declined, tell: true); return; }
        if (p.SaidYes) return;
        // With no network on either side the inviting one starts one now, so that its id can be confirmed.
        if (p.Adds && p.Mine.Net is null)
        {
            var n = DeviceNetwork.Start(_identity, MyName, _options.Os);
            _store.Networks.Add(n);
            _started = n.Id;
            p.Mine = p.Mine with { Net = n.Id };
        }
        if (limited is { } l && p.Adds) p.Other = p.Other with { Headless = l };
        p.SaidYes = true;
        c.Wire.Send(p.Confirm);
        TryFinish(c);
    }

    void TryFinish(Conn c)
    {
        // The other side may have started its network only now; its confirm carries the id then.
        if (c.Pairing is not { SaidYes: true, HeardYes: true } p || (p.Adds ? p.Mine.Net : p.Other.Net) is not { } net) return;
        var (name, os) = (Statement.CleanName(p.Other.Name), Statement.CleanName(p.Other.Os));
        Hash? added = null;
        if (p.Adds)
        {
            try { added = (Net(net) ?? throw RefusedException.NotAllowed()).Add(_identity, c.Spki, p.Other.Headless ? Role.Limited : Role.Full, name, os); }
            catch (RefusedException) { PairingEnds(c, PairError.NotAllowed, tell: true); return; }
        }
        else if (Net(net) is null) _store.Networks.Add(DeviceNetwork.Unknown(net));
        var k = _store.Of(c.Peer);
        // Should the connection break now, we go back for the rest.
        if (!p.Adds) k.Promised = net.ToString();
        (k.Name, k.Os, k.Off) = (name, os, false);
        (_pairing, _started, _joining) = (null, null, false);
        c.Pairing = null;
        c.Nets = [net];
        c.Opened = Clock.Running(); // comparing the digits took its time
        c.Phase = Phase.Syncing;
        Save();
        if (added is { } id) Spread(net, [id], c);
        CloseWindow();
        Emit(new Event.Paired(name));
        if (c.Dialled) Summarise(c);
    }
}
