import Foundation

/// Who belongs here: changing it, and comparing statements with others (§4).
extension NetworkNode {
    // MARK: - Commands

    /// "These are mine": takes back devices that dropped out with the one that had added them.
    public func adopt(_ keys: [DeviceKey]) throws(Failure) {
        for other in keys {
            guard let i = networks.firstIndex(where: { $0.orphans.contains { $0.key == other } }),
                  let orphan = networks[i].orphans.first(where: { $0.key == other }), let spki = networks[i].spki(other)
            else { throw .noSuchDevice }
            var network = networks[i]
            let id = try change { try network.add(signer, spki: spki, role: orphan.role, name: orphan.name, os: orphan.os) }
            networks[i] = network
            save()
            spread(network.id, [id])
        }
        changed()
    }

    /// Removes devices from every network they share with this one. `keys` are all that shouldn't stay, also those that a removed one had
    /// added: the app shows them first (`Device.addedBy`).
    public func remove(_ keys: Set<DeviceKey>) throws(Failure) {
        var news: [(Hash, Hash)] = []
        var problem: Failure?
        // Also where somebody else put us out: it may have been the thief. A network we left is no longer our business.
        for i in networks.indices where keys.contains(where: { networks[i].role($0) != nil }) && !networks[i].hasLeft(key) {
            // A network where it doesn't work must not keep the device in the others.
            var network = networks[i]
            do throws(Failure) {
                let id = try change { try network.remove(signer, keys) }
                if keys.contains(where: { network.role($0) != nil }) { throw Failure.stillIn }
                networks[i] = network
                news.append((network.id, id))
            } catch { problem = error }
        }
        if !news.isEmpty {
            save()
            for (net, id) in news { spread(net, [id]) }
            changed()
        }
        if let problem { throw problem }
        if news.isEmpty { throw .noSuchDevice }
    }

    /// Leaves every network. The statements stay, so that those who are away now hear of it when they call.
    public func leave() throws(Failure) { if !myNetworks.isEmpty { try remove([key]) } }

    /// Forgets every network. The others have to be paired again.
    public func startOver() {
        networks = []
        for other in promising { known[other]!.promised = nil }
        // A new network starts from the wall clock, whatever stamps the old one had come to.
        (order, held, fetch) = (ClipOrder(), nil, nil)
        changed()
    }

    func change(_ body: () throws -> Hash) throws(Failure) -> Hash {
        do { return try body() } catch { throw (error as? DeviceNetwork.Refused).map(Failure.init) ?? .notAllowed }
    }

    // MARK: - After a change

    /// Something about the networks changed: save, tell, and cut off whoever is out.
    func changed() {
        save()
        informed = []
        for conn in conns.values where conn.stage == .up || conn.stage == .greeting {
            let shared = shared(conn.peer)
            if shared.isEmpty || isOff(conn.peer) {
                // Whoever is out is told why.
                for net in conn.nets { for statement in network(net)?.proof(of: key, to: conn.peer) ?? [] { conn.wire.send(statement.message) } }
                conn.wire.send(.error("unauthorized", "not a member"))
                drop(conn)
            } else {
                informed.insert(conn.peer)
                conn.nets = shared
            }
        }
        let members = members()
        for other in files.keys where members[other] == nil {
            files[other]?.close()
            files[other] = nil
        }
        dials = dials.filter { members[$0.key] != nil || known[$0.key]?.promised != nil }
        announce()
        hurry()
        hub.send(.changed)
    }

    /// Passes statements on to everybody connected who may not have them.
    func spread(_ net: Hash, _ ids: [Hash], except: Conn? = nil) {
        guard !ids.isEmpty, let network = network(net) else { return }
        let news = network.statements.filter { ids.contains($0.id) }.map(\.message)
        for conn in conns.values where conn !== except && conn.nets.contains(net) {
            switch conn.stage {
            case .up, .greeting: for message in news { conn.wire.send(message) }
            // It has got our list already, or is about to: what's new goes there in the end.
            case .syncing: conn.sync.late.formUnion(ids)
            case .called, .pairing: break
            }
        }
    }

    // MARK: - Comparing

    /// Our first frame on a connection: which statements we hold.
    func summarise(_ conn: Conn) { sendSummary(conn, conn.nets) }

    private func sendSummary(_ conn: Conn, _ nets: [Hash]) {
        let networks = nets.compactMap(network)
        conn.sync.digests = Dictionary(uniqueKeysWithValues: networks.map { ($0.id, $0.digest) })
        conn.wire.send(.netState(NetState(nets: networks.map { NetSummary(count: UInt32($0.count), digest: conn.sync.digests[$0.id]!.description, net: $0.id.description) })))
    }

    func compared(_ conn: Conn, _ theirs: NetState) {
        // Only once, and not in the middle of a pairing.
        guard conn.stage == .called || (conn.stage == .syncing && !conn.sync.isSent) else { return drop(conn) }
        var digests: [Hash: Hash?] = [:]
        for summary in theirs.nets.prefix(64) { if let net = Hash(summary.net), network(net) != nil { digests[net] = .some(Hash(summary.digest)) } }
        let nets = networks.map(\.id).filter { digests[$0] != nil }
        guard !nets.isEmpty else {
            conn.wire.send(.error("unauthorized", "no common network"))
            return drop(conn)
        }
        conn.nets = nets
        conn.stage = .syncing
        if !conn.isDialled { sendSummary(conn, nets) }
        conn.sync.isSent = true
        // By what the summaries said, not by what is true now: both sides have to come to the same answer.
        if nets.allSatisfy({ digests[$0] == conn.sync.digests[$0] }) { return agreed(conn) }
        // What a member lacks it gets at once; anybody else only what shows that we belong.
        for network in nets.compactMap(network) {
            if network.role(conn.peer) != nil { send(network.statements, conn) } else {
                conn.sync.partial.append(network.id)
                send(network.proof(of: key, to: conn.peer), conn)
            }
        }
        conn.wire.send(.netDone)
    }

    /// Removals first, so that whoever stops halfway knows who is out.
    private func send(_ statements: [Statement], _ conn: Conn) {
        for statement in statements.filter(\.isRemoval) + statements.filter({ !$0.isRemoval }) { conn.wire.send(statement.message) }
    }

    func received(_ statement: Statement, _ conn: Conn) {
        switch conn.stage {
        case .syncing:
            // Anybody may bring some, but not fill our memory: a network has at most 1 024 and they are small.
            conn.sync.size += statement.bytes.count
            if conn.sync.inbox.count < 4096, conn.sync.size <= 16 * 1_048_576 { conn.sync.inbox.append(statement) }
        case .up, .greeting: take([statement], from: conn)
        case .called, .pairing: break
        }
    }

    /// Takes over what is new, whoever brings it, and passes it on.
    private func take(_ incoming: [Statement], from: Conn) {
        let before = members()
        let wasIn = myNetworks.map(\.id)
        var news: [(Hash, [Hash])] = []
        for i in networks.indices {
            let ids = networks[i].take(incoming)
            if !ids.isEmpty { news.append((networks[i].id, ids)) }
        }
        if news.isEmpty { return }
        save()
        for (net, ids) in news { spread(net, ids, except: from) }
        for network in wasIn.compactMap(network) where network.role(key) == nil {
            hub.send(.removed(by: network.removedBy(key).map(name) ?? "?"))
        }
        if before[key] != nil {
            for (other, (member, _)) in members() where before[other] == nil { hub.send(.joined(name: name(of: other), by: name(of: member.addedBy))) }
        }
        changed()
    }

    func statementsDone(_ conn: Conn) {
        guard conn.stage == .syncing, conn.sync.isSent else { return }
        conn.sync.got += 1
        let inbox = conn.sync.inbox
        conn.sync.inbox = []
        take(inbox, from: conn)
        if conn.sync.got > 1 { return agreed(conn) }
        // Second round: whoever turned out to belong gets the rest.
        for network in conn.sync.partial.compactMap(network) where network.role(conn.peer) != nil { send(network.statements, conn) }
        conn.wire.send(.netDone)
    }

    private func agreed(_ conn: Conn) {
        let nets = shared(conn.peer).filter(conn.nets.contains)
        guard !nets.isEmpty, !isOff(conn.peer) else {
            conn.wire.send(.error("unauthorized", "not a member"))
            drop(conn)
            return forgetPromise(conn)
        }
        if let net = promised(conn.peer), nets.contains(net) { known[conn.peer]!.promised = nil }
        conn.nets = nets
        conn.stage = .greeting
        for network in nets.compactMap(network) { send(network.statements.filter { conn.sync.late.contains($0.id) }, conn) }
        conn.sync = Sync()
        informed.insert(conn.peer)
        greet(conn)
    }
}

extension NetworkNode {
    /// It let us in, but never got our yes, so there's nothing to go back for.
    func forgetPromise(_ conn: Conn) {
        guard let net = promised(conn.peer), conn.nets.contains(net) else { return }
        known[conn.peer]?.promised = nil
        networks.removeAll { $0.id == net && $0.spki(key) == nil }
        dials[conn.peer] = nil
        save()
        hub.send(.pairingFailed(.lost))
    }
}

extension Statement {
    var message: Message { .netStatement(NetStatement(sig: b64(signature)), bytes) }
}
