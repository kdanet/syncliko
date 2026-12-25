import Foundation

public struct NetworkMember: Sendable, Equatable {
    public let key: DeviceKey
    public let role: DeviceRole
    public let name: String
    public let os: String
    public let addedBy: DeviceKey
}

/// Who belongs to a network: a pure function of its statements (§3). The same rule as docs/network/model.py.
struct DeviceNetwork: Sendable {
    static let maxAdds = 256
    static let maxStatements = 1024

    enum Refused: Error, Equatable {
        /// This device may not do that here.
        case notAllowed
        /// The network can't take more statements. Only a new one helps.
        case full

        var text: String {
            switch self {
            case .notAllowed: "this device may not change the network"
            case .full: "the network has too many changes; start a new one"
            }
        }
    }

    let id: Hash
    private var byID: [Hash: Statement] = [:]

    // What the statements say, brought up to date by `evaluate` whenever they change.
    /// Entries that ever made their device full, removals aside.
    private var ever: Set<Hash> = []
    private var known: Set<DeviceKey> = []
    private var removals: [Statement] = []
    /// The removals that end an entry.
    private var endings: [Hash: [Statement]] = [:]
    /// Entries that hold.
    private var valid: Set<Hash> = []
    private(set) var members: [DeviceKey: NetworkMember] = [:]

    /// For a device that was just paired and knows only the id. It is filled by `take`.
    init(id: Hash) { self.id = id }

    init(startedBy signer: Signer, name: String, os: String) throws {
        let start = try Statement.start(signer, name: name, os: os)
        id = start.id
        insert(start)
        evaluate()
    }

    /// In the order of their ids, on which every device agrees.
    var statements: [Statement] { byID.values.sorted { $0.id < $1.id } }
    var count: Int { byID.count }
    var isEmpty: Bool { byID.isEmpty }
    var isFull: Bool { byID.count >= Self.maxStatements || byID.values.count(where: \.isAdd) >= Self.maxAdds }
    var digest: Hash { .of(byID.keys.sorted().lazy.map(\.data)) }

    private mutating func insert(_ statement: Statement) { byID[statement.id] = statement }

    // MARK: - Changing

    /// Takes over what is new and proves itself, whoever brings it, in any order. Returns the new ones.
    mutating func take(_ incoming: some Sequence<Statement>) -> [Hash] {
        var pending = incoming.filter { $0.net == id && byID[$0.id] == nil }
        var taken: [Hash] = []
        while !pending.isEmpty {
            // Only what may count is kept, so nobody can fill the store with statements that don't.
            let now = pending.filter(mayBeKept)
            pending.removeAll(where: mayBeKept)
            let before = taken.count
            for statement in now where byID[statement.id] == nil {
                let spki = statement.body == .start ? statement.entry?.spki : byID[statement.via]?.entry?.spki
                // A removal has to arrive also when there is no room for another device.
                guard !(statement.isAdd ? isFull : byID.count >= Self.maxStatements), let spki, statement.isSigned(by: spki) else { continue }
                taken.append(statement.id)
                insert(statement)
            }
            if taken.count == before { break }
            evaluate()
        }
        return taken
    }

    /// A person paired a device here, or said that an orphan is theirs.
    mutating func add(_ signer: Signer, spki: Data, role: DeviceRole, name: String, os: String) throws -> Hash {
        if isFull { throw Refused.full }
        guard members[signer.key]?.role == .full, let via = via(signer.key) else { throw Refused.notAllowed }
        let key = DeviceKey(spki: spki)
        let after = Set(removals.filter { $0.removes(key) }.map(\.id))
        let statement = try Statement.add(signer, net: id, via: via, spki: spki, role: role, after: after, name: name, os: os)
        insert(statement)
        evaluate()
        return statement.id
    }

    /// A person removed devices here. `keys` are all that shouldn't stay: the app has shown who would.
    mutating func remove(_ signer: Signer, _ keys: Set<DeviceKey>) throws -> Hash {
        if byID.count >= Self.maxStatements { throw Refused.full }
        let me = signer.key
        // Also a device that was thrown out or made limited: a thief who strikes first could otherwise not be removed any more.
        let wasFull = ever.contains { byID[$0]?.entry?.key == me }
        guard wasFull || (keys == [me] && known.contains(me)), let via = via(me) else { throw Refused.notAllowed }
        let (targets, keep) = wasFull ? cut(keys) : (keys, [])
        let statement = try Statement.remove(signer, net: id, via: via, targets: targets, keep: keep)
        insert(statement)
        evaluate()
        return statement.id
    }

    // MARK: - Asking

    func role(_ key: DeviceKey) -> DeviceRole? { members[key]?.role }

    /// Named in the statements at all, removed or not.
    func knows(_ key: DeviceKey) -> Bool { known.contains(key) }

    func spki(_ key: DeviceKey) -> Data? { byID.values.lazy.compactMap(\.entry).first { $0.key == key }?.spki }

    func name(_ key: DeviceKey) -> String? { statements.lazy.compactMap(\.entry).first { $0.key == key }?.name }

    /// Whether `key` went by itself.
    func hasLeft(_ key: DeviceKey) -> Bool { members[key] == nil && removals.contains { $0.by == key && $0.removes(key) } }

    /// Who removed `key`, for the message on the removed device.
    func removedBy(_ key: DeviceKey) -> DeviceKey? { removals.first { $0.removes(key) }?.by }

    /// Let in once, never removed, and still out because the device that added them is. The app asks "Are these yours?".
    var orphans: [NetworkMember] {
        var seen: Set<DeviceKey> = []
        return statements.compactMap { statement in
            guard let entry = statement.entry, known.contains(entry.key), members[entry.key] == nil,
                  !removals.contains(where: { $0.removes(entry.key) }), seen.insert(entry.key).inserted
            else { return nil }
            return NetworkMember(key: entry.key, role: entry.role, name: entry.name, os: entry.os, addedBy: statement.by)
        }
    }

    /// What a peer that isn't a member (yet) in our view gets: what our own membership rests on, and why the peer is out.
    func proof(of me: DeviceKey, to peer: DeviceKey) -> [Statement] {
        let entries = byID.values.filter { $0.entry?.key == me }
        let why = removals.filter { $0.removes(peer) || $0.removes(me) }
        return withRoots(Set((entries + why).map(\.id))).sorted().compactMap { byID[$0] }
    }

    // MARK: - The rule

    private mutating func evaluate() {
        (ever, valid, members) = ([], [], [:])
        let adds = statements.filter(\.isAdd)
        if byID[id] != nil {
            ever = [id]
            valid = [id]
        }
        // 1. Everybody who was ever let in as full. A statement counts only under one of its signer's own entries, so pairing a
        //    device again doesn't revive what its key signed before.
        while true {
            let more = adds.filter { $0.entry?.role == .full && !ever.contains($0.id) && maySign($0) }
            if more.isEmpty { break }
            ever.formUnion(more.map(\.id))
        }
        known = Set((ever.compactMap { byID[$0] } + adds.filter(maySign)).compactMap(\.entry?.key))
        // 2. Every removal by one of them counts, for good.
        removals = statements.filter { $0.isRemoval && (maySign($0) || leaves($0)) }
        endings = [:]
        for statement in byID.values {
            guard let key = statement.entry?.key else { continue }
            let after: Set<Hash> = if case .add(_, let after) = statement.body { after } else { [] }
            let ends = removals.filter { $0.removes(key) && !after.contains($0.id) }
            if !ends.isEmpty { endings[statement.id] = ends }
        }
        // 3. Additions that hold, grown from the start, so two devices can't hold each other up.
        while true {
            let more = adds.filter { !valid.contains($0.id) && isBacked($0) }
            if more.isEmpty { break }
            valid.formUnion(more.map(\.id))
        }
        // 4. Members have one that nothing ended.
        for id in valid.sorted() where endings[id] == nil {
            guard let statement = byID[id], let entry = statement.entry else { continue }
            if let old = members[entry.key], old.role >= entry.role { continue }
            members[entry.key] = NetworkMember(key: entry.key, role: entry.role, name: entry.name, os: entry.os, addedBy: statement.by)
        }
    }

    private func maySign(_ s: Statement) -> Bool { ever.contains(s.via) && s.via != s.id && byID[s.via]?.entry?.key == s.by }

    private func leaves(_ s: Statement) -> Bool {
        guard case .remove(let targets, _) = s.body else { return false }
        return targets == [s.by] && known.contains(s.by) && byID[s.via]?.entry?.key == s.by
    }

    private func mayBeKept(_ s: Statement) -> Bool { (s.body == .start && s.id == id) || maySign(s) || leaves(s) }

    private func isBacked(_ add: Statement) -> Bool {
        guard valid.contains(add.via), let entry = byID[add.via]?.entry, entry.key == add.by, entry.role == .full else { return false }
        return (endings[add.via] ?? []).allSatisfy { if case .remove(_, let keep) = $0.body { keep.contains(add.id) } else { false } }
    }

    /// The entry by which `key` signs: one that holds, else any that ever made it full, else (to leave) whichever it has.
    private func via(_ key: DeviceKey) -> Hash? {
        let own = statements.filter { $0.entry?.key == key }.map(\.id)
        let full = own.filter(ever.contains)
        return full.first { valid.contains($0) && endings[$0] == nil } ?? full.first ?? own.first
    }

    /// The given statements and all that lead to them from the start.
    private func withRoots(_ ids: Set<Hash>) -> Set<Hash> {
        var need = ids
        while true {
            let more = need.compactMap { byID[$0]?.via }.filter { !need.contains($0) }
            if more.isEmpty { return need }
            need.formUnion(more)
        }
    }

    /// The targets and `keep` of a removal of `keys`. Only what the others stand on is kept: anything else the removed ones signed may
    /// hide a device nobody has seen.
    private func cut(_ keys: Set<DeviceKey>) -> (Set<DeviceKey>, Set<Hash>) {
        let staying = valid.filter { id in
            guard endings[id] == nil, let key = byID[id]?.entry?.key else { return false }
            return members[key] != nil && !keys.contains(key)
        }
        let adds = withRoots(staying).compactMap { byID[$0] }.filter(\.isAdd)
        let targets = keys.union(adds.map(\.by).filter { members[$0] == nil })
        return (targets, Set(adds.filter { targets.contains($0.by) }.map(\.id)))
    }
}
