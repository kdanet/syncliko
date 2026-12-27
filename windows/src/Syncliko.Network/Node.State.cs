using System.Net;

namespace Syncliko.Network;

// What the loop knows. Nothing here may be touched from outside of it.
public sealed partial class Node
{
    enum Phase
    {
        /// We answered the call and wait for the first frame.
        Called,
        Pairing,
        /// We sent our summary, or are swapping statements.
        Syncing,
        /// Statements are equal; waiting for the other hello.
        Greeting,
        Up,
    }

    /// Comparing statements on one connection.
    sealed class Comparing
    {
        /// We have answered their summary; a second one is an error.
        public bool Began;
        /// How often they said they were done.
        public int Done;
        /// Networks of which only our proof went out so far.
        public List<Hash> Partial = [];
        public List<Statement> Inbox = [];
        /// Bytes that came into it.
        public long Size;
        /// Digests as we sent them: news may come in before the answer does.
        public Dictionary<Hash, Hash> Digests = [];
        /// News from others meanwhile; goes out before our hello.
        public List<Message> Late = [];
    }

    sealed class Conn(Wire wire, Secured s, bool dialled, bool overlay)
    {
        public readonly Wire Wire = wire;
        public readonly Key Peer = s.Peer;
        public readonly byte[] Spki = s.Spki;
        public readonly bool Dialled = dialled, Overlay = overlay;
        public long Opened = Clock.Running();
        public List<Hash> Nets = [];
        public Phase Phase = Phase.Called;
        public Pairing? Pairing;
        public Comparing Comparing = new();
        /// Their last one, while up.
        public Hello Hello = new();
        public long Pinged = Clock.Running();
        /// After waking: must answer a ping sent at this time.
        public long Probe;
        /// Big clips it may fetch at the same time.
        public readonly SemaphoreSlim Wants = new(4);
    }

    sealed class PairingWindow(How how, Invite invite, long until)
    {
        public readonly How How = how;
        public readonly Invite Invite = invite;
        public readonly long Until = until;
        public bool IsUsed;
    }

    sealed record Held(Clip Clip, List<Hash> Nets, long At, bool IsOwn);

    /// A big clip on its way to us.
    sealed class Fetch(ClipHeader header, ulong stamp, Conn from, long at)
    {
        public readonly ClipHeader Header = header;
        public readonly ulong Stamp = stamp;
        public readonly long At = at;
        public readonly MemoryStream Data = new();
        public Conn From = from;
        /// Others who announced it.
        public readonly List<Conn> Others = [];
        public long Asked = Clock.Running();
    }

    /// When to call a device.
    sealed class Calling
    {
        public long Next, Wait;
        public bool IsBusy;
        /// It said goodbye.
        public bool IsAsleep;
        /// Asleep, but worth one call, since we were, too.
        public bool Once;
    }

    sealed class Seen(Found found) { public Found Found = found; public Key? Key; public long Tried; public int Tries; }

    readonly NodeOptions _options;
    readonly Store _store;
    readonly IIdentity _identity;
    /// The port the others know, or 0: any.
    readonly int _wanted;
    readonly Key _me;
    readonly Tls _tls;
    readonly IDiscovery? _discovery;
    readonly string _instance = Discovery.NewInstance();

    /// Tells one start of this program from the next.
    readonly string _run = Crypto.B64(Crypto.Random(9));
    ulong _calls;
    Mode _mode;
    readonly ClipOrder _order = new();
    readonly List<Conn> _conns = [];
    readonly Dictionary<Key, Calling> _calling = [];
    /// The last call of each run of a device, the latest run last.
    readonly Dictionary<Key, List<(string Run, ulong Seq)>> _called = [];

    PairingWindow? _window;
    Conn? _pairing;
    bool _joining;
    /// Changes when the user gives up, so that a call still on its way comes to nothing.
    int _attempt;
    /// A network started for this pairing only.
    Hash? _started;

    Held? _held;
    /// The last few clips with their content and networks, for those who ask for the rest.
    readonly List<(Clip Clip, List<Hash> Nets)> _kept = [];
    readonly List<string> _seen = [];
    Fetch? _fetch;
    /// Servers whose question waits for the user, and since when.
    readonly Dictionary<Key, long> _asked = [];
    /// Servers that needn't ask until then.
    readonly Dictionary<Key, long> _givenUntil = [];
    /// Those who haven't answered our own question yet.
    readonly HashSet<Key> _questioned = [];
    long _questionedAt;
    readonly Dictionary<Key, Files> _files = [];
    readonly Dictionary<string, Seen> _found = [];
    List<IPAddress> _addresses = Addresses.Mine();
    long _addressesChecked;

    /// Automatic copies wait until then: after a long absence the others may know of a removal.
    long _holdUntil;
    long _lastContact;
    readonly HashSet<Key> _informed = [];
    /// We said goodbye and call nobody until then.
    long _quietUntil;

    Node(NodeOptions options, Store store, IIdentity identity, IDiscovery? discovery)
    {
        (_options, _store, _identity, _me, _discovery) = (options, store, identity, identity.Key, discovery);
        _tls = new Tls(identity);
        _order.Learn(store.Highest);
        _mode = store.Paused ? Mode.Paused : Mode.Auto;
        var last = store.Known.Values.Select(k => (long)k.Seen).DefaultIfEmpty().Max();
        if (last != 0 && Clock.Wall() - last > 3_600_000) _holdUntil = Clock.Running() + 3_000;
        _listener = Bind(options, store.Port);
        _port = ((IPEndPoint)_listener.LocalEndPoint!).Port;
        _wanted = options.Port ?? store.Port ?? Port;
        // Not one that only fills in for ours.
        if (store.Port == Port || store.Port is not null && Port != _wanted) return;
        store.Port = Port;
        try { store.Save(); }
        catch { _listener.Dispose(); throw; }
    }

    void Save()
    {
        _store.Highest = _order.Highest;
        try { _store.Save(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { Emit(new Event.Problem($"can't save: {e.Message}")); }
    }

    DeviceNetwork? Net(Hash id) => _store.Networks.Find(n => n.Id == id);
    Role? RoleOf(Hash net, Key key) => Net(net)?.View.RoleOf(key);
    IEnumerable<DeviceNetwork> MyNetworks => _store.Networks.Where(n => n.View.RoleOf(_me) is not null);

    /// Networks both we and `key` belong to.
    List<Hash> Shared(Key key) => MyNetworks.Where(n => n.View.RoleOf(key) is not null).Select(n => n.Id).ToList();

    SortedDictionary<Key, (Member Member, List<Hash> Nets)> Members()
    {
        var all = new SortedDictionary<Key, (Member Member, List<Hash> Nets)>();
        foreach (var n in MyNetworks)
            foreach (var m in n.View.Members.Values)
            {
                if (!all.TryGetValue(m.Key, out var e)) e = (m, []);
                e.Nets.Add(n.Id);
                all[m.Key] = m.Role > e.Member.Role ? (m, e.Nets) : e;
            }
        return all;
    }

    string MyName => Statement.CleanName(_store.Name ?? _options.Name ?? Dns.GetHostName().Split('.')[0]);

    string NameOf(Key key)
    {
        if (key == _me) return MyName;
        if (_store.Known.TryGetValue(key, out var k) && k.Name.Length > 0) return k.Name;
        return _store.Networks.SelectMany(n => n.Statements).FirstOrDefault(s => s.Entry == key)?.Name ?? key.Short;
    }

    /// A network that `key` let us into, but whose statements we haven't got yet.
    Hash? Promised(Key key) => _store.Known.TryGetValue(key, out var k) ? Hash.Parse(k.Promised) : null;
    bool IsOff(Key key) => _store.Known.TryGetValue(key, out var k) && k.Off;
    bool IsLimited(Key key) => Shared(key).All(n => RoleOf(n, key) != Role.Full);
    Conn? Up(Key key) => _conns.Find(c => c.Peer == key && c.Phase == Phase.Up);
    IEnumerable<Conn> AllUp => _conns.Where(c => c.Phase == Phase.Up);

    void Announce()
    {
        if (_discovery is null) return;
        var text = new List<KeyValuePair<string, string>> { new("v", "2"), new("t", string.Join(',', MyNetworks.Select(n => Discovery.Tag(n.Id, _instance)))) };
        if (_window is { How: How.Compare, IsUsed: false }) text.AddRange([new("p", "1"), new("n", MyName), new("k", _me.ToString())]);
        _discovery.Announce(new Announcement(_instance, Port, text));
    }

    Status Status()
    {
        Device Describe(Member m, IReadOnlyList<Hash> nets)
        {
            var known = _store.Known.GetValueOrDefault(m.Key) ?? new Known();
            var link = Up(m.Key) switch { null => Link.Away, { Hello.Mode: "paused" } => Link.Paused, { Overlay: true } => Link.Overlay, _ => Link.Connected };
            return new Device(m.Key, NameOf(m.Key), known.Os.Length > 0 ? known.Os : m.Os, m.Role == Role.Limited, m.AddedBy == m.Key ? null : NameOf(m.AddedBy), link, (long)known.Seen,
                known.Off, nets, _informed.Contains(m.Key));
        }
        var members = Members();
        return new Status(_me, MyName, Port, _mode == Mode.Paused, MyNetworks.Select(n => n.Id).ToList(), members.TryGetValue(_me, out var me) && me.Member.Role == Role.Limited,
            members.Values.Where(m => m.Member.Key != _me).Select(m => Describe(m.Member, m.Nets)).ToList(),
            MyNetworks.SelectMany(n => n.View.Orphans().Select(m => Describe(m, [n.Id]))).ToList());
    }

    /// Something about the networks changed (and is saved): tell, and cut off whoever is out.
    void Changed()
    {
        _informed.Clear();
        foreach (var c in _conns.ToList())
        {
            if (c.Phase is not (Phase.Up or Phase.Greeting)) continue;
            var shared = Shared(c.Peer);
            if (shared.Count == 0 || IsOff(c.Peer))
            {
                // Whoever is out is told why.
                foreach (var n in c.Nets) if (Net(n) is { } net) foreach (var s in net.Proof(_me, c.Peer)) c.Wire.Send(Wrap(s));
                c.Wire.Send(Message.Error("unauthorized", "not a member"));
                Drop(c);
            }
            else
            {
                _informed.Add(c.Peer);
                c.Nets = shared;
            }
        }
        var members = Members();
        foreach (var k in _files.Keys.Where(k => !members.ContainsKey(k)).ToList()) { _files[k].Drop(); _files.Remove(k); }
        foreach (var k in _calling.Keys.Where(k => !members.ContainsKey(k) && Promised(k) is null).ToList()) _calling.Remove(k);
        Announce();
        Emit(new Event.Changed());
    }

    string? Adopt(IReadOnlyCollection<Key> keys)
    {
        string? problem = null;
        foreach (var key in keys)
        {
            var n = _store.Networks.Find(n => n.View.Orphans().Any(m => m.Key == key));
            if (n is null) { problem = "no such device"; break; }
            var m = n.View.Orphans().First(m => m.Key == key);
            Hash id;
            try { id = n.Add(_identity, n.View.SpkiOf(key)!, m.Role, m.Name, m.Os); }
            catch (RefusedException e) { problem = e.Message; break; }
            Save();
            Spread(n.Id, [id], null);
        }
        Changed();
        return problem;
    }

    string? Remove(IReadOnlySet<Key> keys)
    {
        var done = false;
        string? problem = null;
        var spread = new List<(Hash Net, Hash Id)>();
        for (var i = 0; i < _store.Networks.Count; i++)
        {
            // Also where somebody else put us out: it may have been the thief. A network we left is no longer our business.
            if (!keys.Any(k => _store.Networks[i].View.RoleOf(k) is not null) || _store.Networks[i].View.HasLeft(_me)) continue;
            var n = _store.Networks[i].Copy();
            try
            {
                var id = n.Remove(_identity, keys);
                if (keys.Any(k => n.View.RoleOf(k) is not null)) { problem = "the device is still in; start a new network"; continue; }
                _store.Networks[i] = n;
                spread.Add((n.Id, id));
                done = true;
            }
            catch (RefusedException e) { problem = e.Message; }
        }
        if (done)
        {
            Save();
            foreach (var (net, id) in spread) Spread(net, [id], null);
            Changed();
        }
        return problem ?? (done ? null : "no such device");
    }

    void ForgetNetworks()
    {
        if (_pairing is { } p) PairingEnds(p, PairError.Lost, tell: true);
        _store.Networks.Clear();
        _order.Reset();
        _held = null;
        foreach (var k in _store.Known.Values) k.Promised = null;
        Save();
        Changed();
    }

    void SwitchDevice(Key key, bool on)
    {
        _store.Of(key).Off = !on;
        if (on) _calling.Remove(key);
        else foreach (var c in _conns.Where(c => c.Peer == key).ToList()) Drop(c);
        Save();
        Changed();
    }

    void ChangeMode(Mode mode)
    {
        _mode = mode;
        _store.Paused = mode == Mode.Paused;
        if (_store.Paused) _fetch = null;
        Save();
        GreetAgain(null);
        Emit(new Event.Changed());
    }

    // ---- files

    Wire? WireTo(Key key) => Up(key)?.Wire;

    Files FilesOf(Key key)
    {
        if (!_files.TryGetValue(key, out var f)) _files[key] = f = new Files(key, _options.Received, t => Post(() => Reported(t)), _options.Arrived);
        return f;
    }

    void Reported(Transfer t)
    {
        if (t.State is FileState.Done or FileState.Failed && _files.TryGetValue(t.Peer, out var f)) f.Ended(t, WireTo(t.Peer));
        Emit(new Event.File(t with { PeerName = NameOf(t.Peer), At = Clock.Wall() }));
    }
}
