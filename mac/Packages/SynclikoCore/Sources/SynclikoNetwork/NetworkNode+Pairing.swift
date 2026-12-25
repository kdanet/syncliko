import Foundation

/// Letting a new device in (§5).
extension NetworkNode {
    /// Opens a pairing window. With `compare` others find this device in their list, for 2 minutes; else they need the invite, for 5.
    @discardableResult
    public func openPairing(compare: Bool = false) throws(PairingFailure) -> NetworkInvite {
        if pairing != nil { throw .busy }
        let invite = NetworkInvite(key: key, port: port, hosts: Array(addresses.prefix(6)))
        window = Window(how: compare ? .compare : .invite, token: invite.token, until: Clock.running + (compare ? 120_000 : 300_000))
        announce()
        hurry()
        return invite
    }

    /// Closes the window and gives up on a pairing that is going on. With `invite` only if it's still that one: whoever hangs up late must
    /// not close a window opened since.
    public func closePairing(_ invite: NetworkInvite? = nil) {
        if let invite, window?.token != invite.token { return }
        let race = joining
        joining = nil
        race?.cancel()
        if let pairing, let conn = conns[pairing] { pairingFailed(conn, .declined, tell: true) }
        for conn in conns.values where conn.stage == .pairing && conn.isDialled { pairingFailed(conn, .declined, tell: true) }
        closeWindow()
    }

    /// Devices around that are open for pairing.
    public func nearby() -> [(key: DeviceKey, name: String)] {
        found.values.compactMap { finding in
            guard let key = finding.found.key, let name = finding.found.pairing else { return nil }
            return (key, cleanName(name))
        }.sorted { $0.name < $1.name }
    }

    /// Goes to the other device. Follow it with `Event.compare`, `paired` and `pairingFailed`.
    public func join(_ whom: Joining) {
        if pairing != nil || joining != nil || conns.values.contains(where: { $0.stage == .pairing && $0.isDialled }) { return hub.send(.pairingFailed(.busy)) }
        switch whom {
        case .invite(let text):
            guard let invite = NetworkInvite(text), invite.key != key else { return hub.send(.pairingFailed(.badInvite)) }
            joining = dial(.pair(.invite, invite.token, invite.key), invite.key, invite.hosts.map { .address(Addresses.endpoint($0, invite.port)) })
        case .nearby(let other):
            guard other != key, let place = found.values.first(where: { $0.found.key == other })?.found.place else { return hub.send(.pairingFailed(.unreachable)) }
            joining = dial(.pair(.compare, nil, other), other, [.service(place)])
        }
    }

    /// The user compared the digits. `limited` overrides what the new device asked for.
    public func answer(_ yes: Bool, limited: Bool? = nil) {
        guard let conn = pairing.flatMap({ conns[$0] }), var pairing = conn.pairing else { return }
        if !yes { return pairingFailed(conn, .declined, tell: true) }
        // With no network on either side the inviting one starts one now, so that its id can be confirmed.
        if pairing.adds, pairing.mine.net == nil {
            guard let network = try? DeviceNetwork(startedBy: signer, name: myName, os: configuration.os) else { return pairingFailed(conn, .notAllowed, tell: true) }
            networks.append(network)
            conn.started = network.id
            pairing.mine.net = network.id
        }
        if pairing.adds, let limited { pairing.other.headless = limited }
        pairing.saidYes = true
        conn.pairing = pairing
        conn.wire.send(pairing.confirm)
        finishPairing(conn)
    }

    // MARK: - Steps

    /// How we introduce ourselves, with the network we can add to: one we are full in. A device that is paired once more isn't counted twice.
    func card(for peer: DeviceKey) -> Pairing.Card {
        let network = networks.first { $0.role(key) == .full }
        let devices = (network?.members.keys.count { $0 != peer } ?? 1) + alongside
        return Pairing.Card(name: myName, os: configuration.os, headless: configuration.isHeadless, net: network?.id, devices: UInt32(devices))
    }

    func closeWindow() {
        guard window != nil else { return }
        window = nil
        announce()
    }

    func pairingFailed(_ conn: Conn, _ why: PairingFailure, tell: Bool) {
        guard conns[conn.wire.id] != nil else { return }
        conns[conn.wire.id] = nil
        if tell { conn.wire.send(.pairAbort(Reason(reason: why.code))) }
        conn.wire.close()
        if let started = conn.started {
            networks.removeAll { $0.id == started && $0.count == 1 }
            save()
        }
        if conn.isDialled { joining = nil }
        let isOurs = pairing == conn.wire.id
        if isOurs {
            pairing = nil
            // The digits were shown already, so the code is spent.
            if window?.isUsed == true { closeWindow() }
        }
        if isOurs || conn.isDialled { hub.send(.pairingFailed(why)) }
    }

    func pairMessage(_ conn: Conn, _ message: Message, _ header: Data) {
        // An open window, and the first message.
        if case .pairStart(let start) = message, conn.stage == .called {
            guard let window, !window.isUsed, Clock.running < window.until else { return pairingFailed(conn, .expired, tell: true) }
            if pairing != nil, window.how == .compare { return pairingFailed(conn, .busy, tell: true) }
            do throws(PairingFailure) {
                let (pairing, reply) = try Pairing.answer(window.how, me: key, peer: conn.peer, token: window.how == .invite ? window.token : nil, mine: card(for: conn.peer), start, raw: header)
                (conn.pairing, conn.stage) = (pairing, .pairing)
                conn.wire.send(reply)
            } catch { pairingFailed(conn, error, tell: true) }
            return
        }
        guard conn.stage == .pairing, var pairing = conn.pairing else { return drop(conn) }
        // Only when the inviting side has asked its user does the joining one show the digits.
        var isTime = false
        do throws(PairingFailure) {
            switch message {
            case .pairNonce(let nonce): conn.wire.send(try pairing.received(nonce, raw: header))
            case .pairReveal(let reveal):
                conn.wire.send(try pairing.received(reveal))
                isTime = true
            case .pairPending(let pending):
                try pairing.received(pending)
                isTime = true
            case .pairAbort(let abort): return pairingFailed(conn, PairingFailure(code: abort.reason), tell: false)
            case .pairConfirm(let confirm) where pairing.isReady:
                // The other side may have started its network only now.
                if !pairing.adds, pairing.other.net == nil { pairing.other.net = confirm.net.flatMap { Hash($0) } }
                pairing.heardYes = true
                conn.pairing = pairing
                return finishPairing(conn)
            default: throw .suspicious
            }
        } catch { return pairingFailed(conn, error, tell: true) }
        conn.pairing = pairing
        if isTime { askUser(conn, pairing) }
    }

    private func askUser(_ conn: Conn, _ pairing: Pairing) {
        if self.pairing == conn.wire.id { return pairingFailed(conn, .suspicious, tell: true) }
        if let other = self.pairing.flatMap({ conns[$0] }) {
            // Somebody else holds the same code: neither can be trusted.
            pairingFailed(other, .suspicious, tell: true)
            return pairingFailed(conn, .suspicious, tell: true)
        }
        self.pairing = conn.wire.id
        if !pairing.isJoiner {
            window?.isUsed = true
            announce()
        }
        // The other one may be a Mac that brings phones along, or one that is in our network already.
        let isIn = pairing.mine.net != nil && pairing.mine.net == pairing.other.net
        hub.send(.compare(
            digits: pairing.digits, name: cleanName(pairing.other.name), os: cleanName(pairing.other.os),
            devices: Int(pairing.mine.devices) + (isIn ? 1 : max(1, Int(pairing.other.devices))), adds: pairing.adds,
            limited: pairing.adds ? pairing.other.headless : pairing.mine.headless
        ))
    }

    /// Trust is stored only after our user's OK and the peer's. Then the member signs the add, and comparing statements does the rest.
    private func finishPairing(_ conn: Conn) {
        guard let pairing = conn.pairing, pairing.saidYes, pairing.heardYes else { return }
        guard let net = pairing.adds ? pairing.mine.net : pairing.other.net else { return pairingFailed(conn, .suspicious, tell: true) }
        let (peer, name, os) = (conn.peer, cleanName(pairing.other.name), cleanName(pairing.other.os))
        if pairing.adds {
            guard let i = networks.firstIndex(where: { $0.id == net }),
                  let id = try? networks[i].add(signer, spki: conn.spki, role: pairing.other.headless ? .limited : .full, name: name, os: os)
            else { return pairingFailed(conn, .notAllowed, tell: true) }
            save()
            spread(net, [id])
        } else if network(net) == nil { networks.append(DeviceNetwork(id: net)) }
        var device = known[peer] ?? .init()
        (device.name, device.os, device.off) = (name, os, false)
        // Should the connection break now, we go back for the rest.
        if !pairing.adds { device.promised = net.description }
        known[peer] = device
        if let endpoint = conn.endpoint { remember(endpoint, of: peer) }
        (self.pairing, joining) = (nil, nil)
        (conn.pairing, conn.started, conn.nets, conn.stage) = (nil, nil, [net], .syncing)
        closeWindow()
        save()
        hub.send(.paired(name: name))
        if conn.isDialled { summarise(conn) }
    }
}
