namespace Syncliko.Network;

public sealed record Member(Key Key, Role Role, string Name, string Os, Key AddedBy);

/// <summary>A change that this device may not make, or that the network can't take.</summary>
public sealed class RefusedException(string message, bool full = false) : Exception(message)
{
    /// <summary>The network can't take more statements. Only a new one helps.</summary>
    public bool IsFull { get; } = full;
    internal static RefusedException NotAllowed() => new("this device may not change the network");
    internal static RefusedException Full() => new("the network has too many changes; start a new one", full: true);
}

/// <summary>A network: a set of signed statements. Who belongs to it follows from them alone (§3), see <see cref="View"/>.</summary>
public sealed class DeviceNetwork
{
    public const int MaxAdds = 256;
    public const int MaxStatements = 1024;

    readonly SortedDictionary<Hash, Statement> _all;
    View? _view;

    DeviceNetwork(Hash id, SortedDictionary<Hash, Statement> all) { Id = id; _all = all; }

    public Hash Id { get; }
    public IReadOnlyCollection<Statement> Statements => _all.Values;
    public int Count => _all.Count;
    internal Statement? this[Hash id] => _all.GetValueOrDefault(id);

    public static DeviceNetwork Start(IIdentity signer, string name, string os)
    {
        var s = Statement.Start(signer, name, os);
        return new DeviceNetwork(s.Id, new() { [s.Id] = s });
    }

    /// <summary>For a device that was just paired and knows only the id. It is filled by <see cref="Take"/>.</summary>
    public static DeviceNetwork Unknown(Hash id) => new(id, []);

    public DeviceNetwork Copy() => new(Id, new(_all));

    public bool IsFull => _all.Count >= MaxStatements || _all.Values.Count(s => s.Kind == StatementKind.Add) >= MaxAdds;
    public Hash Digest => Crypto.Sha256([.. _all.Keys.Select(id => id.ToBytes())]);

    /// <summary>What the statements say now. Computed once per change.</summary>
    public View View => _view ??= new View(this);

    void Put(Statement s) { _all[s.Id] = s; _view = null; }

    /// <summary>Takes over what is new and proves itself, whoever brings it, in any order. Returns the new ones.</summary>
    public List<Hash> Take(IEnumerable<Statement> incoming)
    {
        var pending = incoming.Where(s => s.Net == Id && !_all.ContainsKey(s.Id)).ToList();
        var taken = new List<Hash>();
        while (true)
        {
            var view = View;
            // Only what may count is kept, so nobody can fill the store with statements that don't.
            var now = pending.Where(view.MayBeKept).ToList();
            pending = pending.Where(s => !view.MayBeKept(s)).ToList();
            var before = taken.Count;
            foreach (var s in now)
            {
                var spki = s.Kind == StatementKind.Start ? s.Spki : this[s.Via] is { Entry: not null } e ? e.Spki : null;
                // A removal has to arrive also when there is no room for another device.
                var isFull = s.Kind == StatementKind.Add ? IsFull : _all.Count >= MaxStatements;
                if (_all.ContainsKey(s.Id) || isFull || spki is null || !s.IsSignedBy(spki)) continue;
                taken.Add(s.Id);
                Put(s);
            }
            if (taken.Count == before) return taken;
        }
    }

    /// <summary>A person paired a device here, or said that an orphan is theirs.</summary>
    /// <exception cref="RefusedException"/>
    public Hash Add(IIdentity signer, byte[] spki, Role role, string name, string os)
    {
        if (IsFull) throw RefusedException.Full();
        var view = View;
        if (view.RoleOf(signer.Key) != Role.Full || view.ViaOf(signer.Key) is not { } via) throw RefusedException.NotAllowed();
        var key = Key.OfSpki(spki);
        var s = Statement.Add(signer, Id, via, spki, role, view.Removals.Where(r => r.Targets.Contains(key)).Select(r => r.Id), name, os);
        Put(s);
        return s.Id;
    }

    /// <summary>A person removed devices here. `keys` are all that shouldn't stay: the app has shown who would.</summary>
    /// <exception cref="RefusedException"/>
    public Hash Remove(IIdentity signer, IReadOnlySet<Key> keys)
    {
        if (_all.Count >= MaxStatements) throw RefusedException.Full();
        var view = View;
        var me = signer.Key;
        // Also a device that was thrown out or made limited: a thief who strikes first could otherwise not be removed any more.
        var wasFull = view.WasEverFull(me);
        if (!wasFull && !(keys.Count == 1 && keys.Contains(me) && view.Knows(me))) throw RefusedException.NotAllowed();
        var (targets, keep) = wasFull ? view.Cut(keys) : (keys, []);
        var s = Statement.Remove(signer, Id, view.ViaOf(me) ?? throw RefusedException.NotAllowed(), targets, keep);
        Put(s);
        return s.Id;
    }

    /// <summary>What a peer that isn't a member (yet) in our view gets: what our own membership rests on, and why the peer is out.</summary>
    public List<Statement> Proof(Key me, Key peer)
    {
        var view = View;
        var need = new SortedSet<Hash>(_all.Values.Where(s => s.Entry == me).Select(s => s.Id));
        need.UnionWith(view.Removals.Where(r => r.Targets.Contains(peer) || r.Targets.Contains(me)).Select(r => r.Id));
        AddVias(need);
        return need.Select(id => this[id]).OfType<Statement>().ToList();
    }

    /// <summary>Everything the statements in `need` rest on.</summary>
    internal void AddVias(SortedSet<Hash> need)
    {
        while (true)
        {
            var more = need.Select(id => this[id]?.Via).OfType<Hash>().Where(v => !need.Contains(v)).ToList();
            if (more.Count == 0) return;
            need.UnionWith(more);
        }
    }
}

/// <summary>Who belongs to a network: a pure function of its statements. The same rule as docs/network/model.py.</summary>
public sealed class View
{
    readonly DeviceNetwork _net;
    readonly Dictionary<Hash, Key> _keys = [];
    /// Entries that ever made their device full, removals aside.
    readonly SortedSet<Hash> _ever = [];
    /// Entries that hold.
    readonly SortedSet<Hash> _valid = [];
    readonly HashSet<Key> _known = [];
    readonly SortedDictionary<Key, Member> _members = [];

    public IReadOnlyDictionary<Key, Member> Members => _members;
    internal List<Statement> Removals { get; }

    internal View(DeviceNetwork net)
    {
        _net = net;
        var all = net.Statements;
        foreach (var s in all) if (s.Entry is { } key) _keys[s.Id] = key;
        if (_keys.ContainsKey(net.Id)) { _ever.Add(net.Id); _valid.Add(net.Id); }
        var adds = all.Where(s => s.Kind == StatementKind.Add).ToList();

        // 1. Everybody who was ever let in as full. A statement counts only under one of its signer's own entries, so pairing a device
        //    again doesn't revive what its key signed before.
        Grow(_ever, adds.Where(s => s.Role == Role.Full), MaySign);
        _known.UnionWith(_ever.Select(e => _keys[e]));
        _known.UnionWith(adds.Where(MaySign).Select(s => _keys[s.Id]));

        // 2. Every removal by one of them counts, for good.
        Removals = all.Where(s => s.Kind == StatementKind.Remove && (MaySign(s) || Leaves(s))).ToList();

        // 3. Additions that hold, grown from the start, so two devices can't hold each other up.
        Grow(_valid, adds, IsBacked);

        // 4. Members have one that nothing ended.
        foreach (var id in _valid)
        {
            var s = net[id]!;
            if (EndedBy(s).Any()) continue;
            if (_members.TryGetValue(_keys[id], out var old) && old.Role >= s.Role) continue;
            _members[_keys[id]] = MemberOf(s);
        }
    }

    static void Grow(SortedSet<Hash> set, IEnumerable<Statement> from, Func<Statement, bool> belongs)
    {
        var rest = from.ToList();
        while (true)
        {
            var more = rest.Where(s => !set.Contains(s.Id) && belongs(s)).Select(s => s.Id).ToList();
            if (more.Count == 0) return;
            set.UnionWith(more);
        }
    }

    static Member MemberOf(Statement s) => new(s.Entry!.Value, s.Role, s.Name, s.Os, s.By);

    bool MaySign(Statement s) => _ever.Contains(s.Via) && _keys[s.Via] == s.By && s.Via != s.Id;

    bool Leaves(Statement s) =>
        s.Kind == StatementKind.Remove && s.Targets.Count == 1 && s.Targets.Contains(s.By) && _known.Contains(s.By) && _keys.TryGetValue(s.Via, out var k) && k == s.By;

    internal bool MayBeKept(Statement s) => s.Kind == StatementKind.Start ? s.Id == _net.Id : MaySign(s) || Leaves(s);

    IEnumerable<Statement> EndedBy(Statement entry)
    {
        var key = _keys[entry.Id];
        return Removals.Where(r => r.Targets.Contains(key) && !entry.After.Contains(r.Id));
    }

    bool IsBacked(Statement add)
    {
        if (!_valid.Contains(add.Via)) return false;
        var e = _net[add.Via]!;
        return _keys[e.Id] == add.By && e.Role == Role.Full && EndedBy(e).All(r => r.Keep.Contains(add.Id));
    }

    /// <summary>The entry by which `key` signs: one that holds, else any that ever made it full, else (to leave) whichever it has.</summary>
    internal Hash? ViaOf(Key key)
    {
        var own = _ever.Where(id => _keys[id] == key).ToList();
        foreach (var id in own) if (_valid.Contains(id) && !EndedBy(_net[id]!).Any()) return id;
        if (own.Count > 0) return own[0];
        foreach (var (id, k) in _keys) if (k == key) return id;
        return null;
    }

    internal bool WasEverFull(Key key) => _ever.Any(e => _keys[e] == key);

    /// <summary>The targets and `keep` of a removal of `keys`. Only what the others stand on is kept: anything else the removed ones signed
    /// may hide a device nobody has seen.</summary>
    internal (IReadOnlySet<Key> Targets, List<Hash> Keep) Cut(IReadOnlySet<Key> keys)
    {
        var need = new SortedSet<Hash>(_valid.Where(id => _members.ContainsKey(_keys[id]) && !keys.Contains(_keys[id]) && !EndedBy(_net[id]!).Any()));
        _net.AddVias(need);
        var adds = need.Select(id => _net[id]!).Where(s => s.Kind == StatementKind.Add).ToList();
        var targets = new SortedSet<Key>(keys);
        targets.UnionWith(adds.Select(a => a.By).Where(by => !_members.ContainsKey(by)));
        return (targets, adds.Where(a => targets.Contains(a.By)).Select(a => a.Id).ToList());
    }

    /// <summary>Let in once, never removed, and still out because the device that added them is. The app asks "Are these yours?".</summary>
    public List<Member> Orphans() =>
        _net.Statements.Where(s => s.Entry is { } key && _known.Contains(key) && !_members.ContainsKey(key) && !Removals.Any(r => r.Targets.Contains(key)))
            .Select(MemberOf).DistinctBy(m => m.Key).ToList();

    public Role? RoleOf(Key key) => _members.TryGetValue(key, out var m) ? m.Role : null;

    /// <summary>Named in the statements at all, removed or not.</summary>
    public bool Knows(Key key) => _known.Contains(key);

    /// <summary>It went by itself.</summary>
    internal bool HasLeft(Key key) => !_members.ContainsKey(key) && Removals.Any(r => r.By == key && r.Targets.Contains(key));

    public byte[]? SpkiOf(Key key) => _net.Statements.FirstOrDefault(s => s.Entry == key)?.Spki;

    /// <summary>Who removed `key`, for the message on the removed device.</summary>
    public Key? RemovedBy(Key key) => Removals.FirstOrDefault(r => r.Targets.Contains(key))?.By;
}
