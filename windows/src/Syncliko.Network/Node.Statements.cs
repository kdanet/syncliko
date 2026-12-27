namespace Syncliko.Network;

// Comparing statements (§4): two rounds, then hello.
public sealed partial class Node
{
    static NetStatement Wrap(Statement s) => new() { Sig = Crypto.B64(s.Signature), Payload = s.Bytes };

    /// Removals first, so that whoever stops halfway knows who is out.
    static IEnumerable<Message> Ordered(IEnumerable<Statement> all) => all.OrderBy(s => s.Kind != StatementKind.Remove).Select(Wrap);

    /// Passes statements on to everybody connected who may not have them. They have to be saved by then.
    void Spread(Hash net, IReadOnlyCollection<Hash> ids, Conn? except)
    {
        if (ids.Count == 0 || Net(net) is not { } n) return;
        var news = ids.Select(id => n[id]).OfType<Statement>().Select(Wrap).ToList();
        foreach (var c in _conns)
        {
            if (c == except || !c.Nets.Contains(net)) continue;
            if (c.Phase is Phase.Up or Phase.Greeting) foreach (var m in news) c.Wire.Send(m);
            else if (c.Phase == Phase.Syncing) c.Comparing.Late.AddRange(news);
        }
    }

    void SendSummary(Conn c, IEnumerable<Hash> nets) => c.Wire.Send(new NetState
    {
        Nets = nets.Select(Net).OfType<DeviceNetwork>().Select(n => new NetSummary { Count = (uint)n.Count, Digest = n.Digest.ToString(), Net = n.Id.ToString() }).ToList(),
    });

    /// The dialling side begins.
    void Summarise(Conn c)
    {
        SendSummary(c, c.Nets);
        foreach (var id in c.Nets) if (Net(id) is { } n) c.Comparing.Digests[id] = n.Digest;
    }

    void Compare(Conn c, NetState theirs)
    {
        // Once, at the start.
        if (!(c.Phase == Phase.Called || c.Phase == Phase.Syncing && !c.Comparing.Began)) { Drop(c); return; }
        var equal = true;
        var nets = new List<Hash>();
        foreach (var s in theirs.Nets)
        {
            if (Hash.Parse(s.Net) is not { } id || Net(id) is not { } n || nets.Contains(id)) continue;
            nets.Add(id);
            var sent = c.Comparing.Digests.TryGetValue(id, out var d) ? d : n.Digest;
            equal &= Hash.Parse(s.Digest) == sent;
        }
        if (nets.Count == 0)
        {
            c.Wire.Send(Message.Error("unauthorized", "no common network"));
            Drop(c);
            return;
        }
        if (!c.Dialled) SendSummary(c, nets);
        c.Nets = nets;
        c.Phase = Phase.Syncing;
        c.Comparing = new Comparing { Began = true, Late = c.Comparing.Late };
        if (equal) { Agreed(c); return; }
        foreach (var id in nets)
        {
            var n = Net(id)!;
            // What a member lacks it gets at once; anybody else only what shows that we belong.
            var isMember = n.View.RoleOf(c.Peer) is not null;
            if (!isMember) c.Comparing.Partial.Add(id);
            foreach (var m in Ordered(isMember ? n.Statements : n.Proof(_me, c.Peer))) c.Wire.Send(m);
        }
        c.Wire.Send(new NetDone());
    }

    void Got(Conn c, Statement s)
    {
        if (c.Phase == Phase.Syncing)
        {
            c.Comparing.Size += s.Bytes.Length + s.Signature.Length;
            if (c.Comparing.Size > 8 << 20) Drop(c);
            else c.Comparing.Inbox.Add(s);
        }
        else if (c.Phase is Phase.Up or Phase.Greeting) Take([s], c);
    }

    /// Takes over what is new, whoever brings it, and passes it on.
    void Take(List<Statement> incoming, Conn from)
    {
        var before = Members();
        var wasIn = MyNetworks.ToList();
        var news = _store.Networks.Select(n => (n.Id, Ids: n.Take(incoming))).Where(n => n.Ids.Count > 0).ToList();
        if (news.Count == 0) return;
        Save();
        foreach (var (net, ids) in news) Spread(net, ids, from);
        foreach (var n in wasIn)
            if (n.View.RoleOf(_me) is null) Emit(new Event.Removed(n.View.RemovedBy(_me) is { } k ? NameOf(k) : "?"));
        if (before.ContainsKey(_me))
            foreach (var (key, (m, _)) in Members())
                if (key != _me && !before.ContainsKey(key)) Emit(new Event.Joined(m.Name, NameOf(m.AddedBy)));
        Changed();
    }

    void Done(Conn c)
    {
        if (c.Phase != Phase.Syncing) return;
        var s = c.Comparing;
        s.Done++;
        var inbox = s.Inbox;
        s.Inbox = [];
        Take(inbox, c);
        if (s.Done > 1) { Agreed(c); return; }
        // Second round: whoever turned out to belong gets the rest.
        foreach (var id in s.Partial)
            if (Net(id) is { } n && n.View.RoleOf(c.Peer) is not null) foreach (var m in Ordered(n.Statements)) c.Wire.Send(m);
        s.Partial = [];
        c.Wire.Send(new NetDone());
    }

    void Agreed(Conn c)
    {
        c.Nets = Shared(c.Peer).Where(c.Nets.Contains).ToList();
        if (c.Nets.Count == 0 || IsOff(c.Peer))
        {
            c.Wire.Send(Message.Error("unauthorized", "not a member"));
            // We were told that we are in, and the statements we have just swapped say otherwise: the other side never got our yes.
            if (Promised(c.Peer) is { } net && RoleOf(net, _me) is null) ForgetPromise(c.Peer, net);
            Drop(c);
            return;
        }
        foreach (var m in c.Comparing.Late) c.Wire.Send(m);
        c.Comparing = new Comparing();
        c.Phase = Phase.Greeting;
        _informed.Add(c.Peer);
        if (_store.Known.TryGetValue(c.Peer, out var k)) k.Promised = null;
        if (!c.Dialled) return;
        _calls++;
        c.Wire.Send(MyHello());
    }
}
