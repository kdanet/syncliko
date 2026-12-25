import Foundation
import Network

/// Listening, calling, and keeping one connection per device (§1, §6).
extension NetworkNode {
    // MARK: - Listening

    func ownAddresses() -> [String] { configuration.bind.map { [$0] } ?? Addresses.own() }

    func listen(_ port: UInt16) async -> (NWListener, UInt16)? {
        guard let parameters = try? Secure.parameters(configuration.identity, queue: queue), let wanted = NWEndpoint.Port(rawValue: port) else { return nil }
        // Our own closed connections stay on the port for up to 30 s after a restart. Others may know no other port than this.
        parameters.allowLocalEndpointReuse = true
        if let bind = configuration.bind { parameters.requiredLocalEndpoint = .hostPort(host: .init(bind), port: wanted) }
        guard let listener = try? configuration.bind == nil ? NWListener(using: parameters, on: wanted) : NWListener(using: parameters) else { return nil }
        listener.newConnectionHandler = { [weak self] connection in self?.assumeIsolated { $0.accept(connection) } }
        let (states, report) = AsyncStream.makeStream(of: Bool.self)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready: report.yield(true)
            case .failed, .waiting:
                report.yield(false)
                self?.assumeIsolated { if let listener, $0.listener === listener { $0.listenerFailed() } }
            default: break
            }
        }
        listener.start(queue: queue)
        for await isReady in states {
            guard isReady, let port = listener.port?.rawValue else { break }
            return (listener, port)
        }
        listener.cancel()
        return nil
    }

    /// Bonjour restarted, or the network changed. The port stays: others know it.
    private func listenerFailed() {
        listener?.cancel()
        listener = nil
        listenerRetry.at = Clock.running + listenerRetry.wait
        listenerRetry.wait = min(listenerRetry.wait * 2, 30_000)
        hurry()
    }

    private func listenAgain() async {
        listenerRetry.at = Clock.running + 30_000
        guard let (listener, _) = await listen(port) else {
            listenerRetry.at = Clock.running + listenerRetry.wait
            listenerRetry.wait = min(listenerRetry.wait * 2, 30_000)
            return
        }
        if isStopped || self.listener != nil { return listener.cancel() }
        self.listener = listener
        listenerRetry.wait = 1_000
        announce()
    }

    /// Looks for others with Bonjour, again after a while if that breaks off, for instance because the system restarted it.
    func browse() {
        guard configuration.discovers else { return }
        browser?.cancel()
        browser = Discovery.browse(except: instance, queue: queue) { [weak self] found in
            self?.assumeIsolated { $0.discovered(found) }
        } failed: { [weak self] in
            self?.assumeIsolated {
                $0.browser?.cancel()
                $0.browser = nil
                $0.browserRetry = Clock.running + 5_000
            }
        }
    }

    /// Tells Bonjour what it may know about us.
    func announce() {
        guard configuration.discovers, let listener else { return }
        let isOpen = window.map { $0.how == .compare && !$0.isUsed } ?? false
        let record = Discovery.record(myNetworks.map(\.id), instance: instance, pairing: isOpen ? (myName, key) : nil)
        listener.service = NWListener.Service(name: instance, type: NetworkProtocol.bonjourType, txtRecord: record)
    }

    private func accept(_ connection: NWConnection) {
        guard !isStopped else { return connection.cancel() }
        // Make room by dropping the oldest one that hasn't finished TLS. Refusing newcomers instead would let any host on the network
        // lock our devices out with idle connections.
        if arriving.count >= 32, let oldest = arriving.keys.min() { arriving[oldest]?.cancel() }
        nextArrival += 1
        let id = nextArrival
        arriving[id] = Handshake(connection, queue: queue) { [weak self] secured in
            guard let self else { return connection.cancel() }
            assumeIsolated {
                $0.arriving[id] = nil
                if let secured { $0.arrived(secured) }
            }
        }
    }

    private func arrived(_ secured: Secured) {
        // Strangers share four places. Whoever the statements name has one of its own, so it can't be shut out.
        func isStranger(_ key: DeviceKey) -> Bool { !networks.contains { $0.knows(key) } }
        guard !isStopped, secured.peer != key,
              !isStranger(secured.peer) || conns.values.count(where: { $0.stage == .called && isStranger($0.peer) }) < 4,
              // Of its own places, too, there is an end: a removed device is known for good.
              conns.values.count(where: { $0.peer == secured.peer && !$0.isDialled && $0.stage != .up }) < 8
        else { return secured.connection.cancel() }
        open(secured, isDialled: false, nets: [], stage: .called)
    }

    @discardableResult
    private func open(_ secured: Secured, isDialled: Bool, nets: [Hash], stage: Conn.Stage) -> Conn {
        let id = nextConn
        nextConn += 1
        let wire = Wire(id: id, secured, queue: queue) { [weak self] event in self?.assumeIsolated { $0.incoming(id, event) } }
        let conn = Conn(wire, secured, isDialled: isDialled, nets: nets, stage: stage)
        conns[id] = conn
        hurry()
        return conn
    }

    // MARK: - Calling

    @discardableResult
    func dial(_ callee: Callee, _ expected: DeviceKey?, _ places: [Place]) -> Race {
        let (identity, queue) = (configuration.identity, queue)
        return Race(places, queue: queue, parameters: { try Secure.parameters(identity, expected: expected, queue: queue) }) { [weak self] result in
            guard let self else { result?.0.connection.cancel(); return }
            assumeIsolated { $0.dialled(callee, result) }
        }
    }

    private func dialled(_ callee: Callee, _ result: (secured: Secured, place: Place)?) {
        if isStopped { result?.secured.connection.cancel(); return }
        switch callee {
        case .pair(let how, let token, let other):
            // Closed meanwhile?
            guard joining != nil else { result?.secured.connection.cancel(); return }
            guard let result else {
                joining = nil
                return hub.send(.pairingFailed(.unreachable))
            }
            let conn = open(result.secured, isDialled: true, nets: [], stage: .pairing)
            let (pairing, first) = Pairing.join(how, me: key, peer: other, token: token, mine: card(for: conn.peer))
            conn.pairing = pairing
            conn.wire.send(first)
        case .member(let other):
            dials[other]?.isBusy = false
            // We said goodbye while the call was on its way.
            if Clock.running < asleepUntil { result?.secured.connection.cancel(); return }
            guard let result else {
                if dials[other]?.isTrial == true { return dials[other] = Dial(isAsleep: true) }
                return delay(other, atLeast: 1_000, atMost: 60_000)
            }
            guard up(other) == nil else { return result.secured.connection.cancel() }
            // The address that worked comes first next time.
            if let endpoint = Addresses.endpoint(of: result.secured.remote) { remember(endpoint, of: other) }
            summarise(open(result.secured, isDialled: true, nets: networks.filter { $0.knows(other) || $0.id == promised(other) }.map(\.id), stage: .syncing))
        case .found(let instance, let nets):
            guard let result else { return }
            if Clock.running < asleepUntil { return result.secured.connection.cancel() }
            let peer = result.secured.peer
            found[instance]?.key = peer
            guard peer != key, up(peer) == nil else { return result.secured.connection.cancel() }
            if known[peer] != nil, let endpoint = Addresses.endpoint(of: result.secured.remote) { remember(endpoint, of: peer) }
            summarise(open(result.secured, isDialled: true, nets: nets, stage: .syncing))
        }
    }

    func remember(_ endpoint: Endpoint, of key: DeviceKey) {
        var all = known[key, default: .init()].endpoints
        all.removeAll { $0 == endpoint }
        known[key, default: .init()].endpoints = Array(([endpoint] + all).prefix(8))
    }

    /// Calls again later, each time a little later than the last. A fifth is left to chance, so that two devices don't keep in step.
    private func delay(_ key: DeviceKey, atLeast: UInt64, atMost: UInt64) {
        var dial = dials[key] ?? Dial()
        dial.wait = min(max(dial.wait * 2, atLeast), atMost)
        dial.next = max(dial.next, Clock.running + dial.wait * 4 / 5 + UInt64.random(in: 0...dial.wait * 2 / 5))
        dials[key] = dial
    }

    /// Whether we ever call it. What others say about themselves is remembered only then.
    private func isCalled(_ other: DeviceKey) -> Bool { members()[other] != nil || promised(other) != nil }

    /// Something changed for the better: no more waiting.
    func callSoon() {
        for key in dials.keys {
            dials[key]!.next = Clock.running
            dials[key]!.wait = 0
        }
    }

    /// Bonjour's list changed.
    func discovered(_ all: [Discovery.Found]) {
        let now = Clock.running
        let (old, before) = (found, nearby().map(\.key))
        found = [:]
        defer { if nearby().map(\.key) != before { hub.send(.nearby) } }
        for new in all {
            var finding = old[new.instance] ?? Finding(found: new)
            let isNews = old[new.instance]?.found != new
            finding.found = new
            found[new.instance] = finding
            // It announces itself, so it's awake.
            if isNews, let key = finding.key, dials[key] != nil {
                (dials[key]!.isAsleep, dials[key]!.wait) = (false, 0)
                dials[key]!.next = min(dials[key]!.next, now + 500)
            }
        }
        hurry()
    }

    /// Calls devices whose tag shows that they know one of our networks, but not yet which device they are.
    private func callFound(_ now: UInt64) {
        for (instance, finding) in found where finding.key == nil && (finding.tried == 0 || now.less(finding.tried) > 30_000) {
            let nets = myNetworks.map(\.id).filter { finding.found.tags.contains(Discovery.tag($0, instance)) }
            if nets.isEmpty { continue }
            found[instance]?.tried = now
            dial(.found(instance, nets), nil, [.service(finding.found.place)])
        }
    }

    private func callMembers(_ now: UInt64) {
        for other in Set(members().keys).union(promising) where other != key && !isOff(other) && !conns.values.contains(where: { $0.peer == other }) {
            var places = (known[other]?.endpoints ?? []).map(Place.address)
            places.insert(contentsOf: found.values.filter { $0.key == other }.map { .service($0.found.place) }, at: min(1, places.count))
            if places.isEmpty { continue }
            // The one with the greater key calls at once, the other gives it two seconds.
            let dial = dials[other] ?? Dial(next: key > other ? now : now + 2_000)
            dials[other] = dial
            if dial.isBusy || dial.isAsleep || now < dial.next { continue }
            dials[other]!.isBusy = true
            self.dial(.member(other), other, places)
        }
    }

    // MARK: - Messages

    private func incoming(_ id: Int, _ event: Wire.Event) {
        guard let conn = conns[id] else { return }
        guard case .message(let message, let header) = event else { return closed(conn) }
        let isUp = conn.stage == .up
        switch message {
        case .pairStart, .pairNonce, .pairReveal, .pairPending, .pairConfirm, .pairAbort: pairMessage(conn, message, header)
        case .netState(let state): compared(conn, state)
        case .netStatement(let header, let payload):
            if let signature = unb64(header.sig), let statement = Statement(bytes: payload, signature: signature) { received(statement, conn) }
        case .netDone: statementsDone(conn)
        case .hello(let hello): greeted(conn, hello)
        case .bye(let bye):
            if bye.reason == "sleep", isCalled(conn.peer) { dials[conn.peer, default: .init()].isAsleep = true }
            drop(conn)
        case .error(let error) where !isUp:
            drop(conn)
            if error.code == "unauthorized" { forgetPromise(conn) }
            if error.code == "busy", isCalled(conn.peer) { dials[conn.peer, default: .init()].next = Clock.running + 5_000 }
        case .error(let error) where error.code == "gone": if fetch?.header.id == error.message { fetchElsewhere(id) }
        case .error(let error) where error.code == "rejected": hub.send(.refused(error.message))
        case .error, .pong, .ping, .netInvite: break
        case _ where !isUp: drop(conn)
        case .peers(let peers): learnAddresses(conn, peers)
        case .clip(let header, let content): received(header, content, conn)
        case .clipChunk(let at, let data): received(at, data, conn)
        case .want(let want): wanted(want, conn)
        // From the one that has it: nobody passes these on, whatever `device` says.
        case .ack(let ack): hub.send(.delivered(id: ack.id, to: name(of: conn.peer)))
        case .requestLatest: bringUpToDate(conn)
        case .askClip: askedForClip(conn)
        case .fileOffer, .fileAccept, .fileChunk, .fileEnd, .fileProgress, .fileDone, .fileCancel:
            let isTrusted = !isLimited(conn.peer)
            withFiles(conn.peer) { files, _ in files.received(message, conn.wire, trusted: isTrusted) }
        }
    }

    // MARK: - hello

    private var hello: Message {
        .hello(Hello(
            appVersion: configuration.version, current: order.current(Clock.running), deviceName: myName, features: ["files"], highest: order.highest, images: [],
            mode: mode.rawValue, now: Clock.wall, os: configuration.os, protocolVersion: UInt32(NetworkProtocol.version), run: run, seq: seq
        ))
    }

    /// Statements are equal: the dialler says hello.
    func greet(_ conn: Conn) {
        guard conn.isDialled else { return }
        seq += 1
        conn.wire.send(hello)
    }

    /// Tells connected devices what changed about us, for instance a higher stamp.
    func greetAgain(except: Conn? = nil) { for conn in conns.values where conn !== except && conn.stage == .up { conn.wire.send(hello) } }

    private func greeted(_ conn: Conn, _ new: Hello) {
        let peer = conn.peer
        let isLimited = isLimited(peer)
        if !isLimited, !order.learn(new.highest) { return drop(conn) }
        if conn.stage == .up {
            let old = conn.hello
            (conn.hello.mode, conn.hello.highest, conn.hello.deviceName) = (new.mode, max(old.highest, new.highest), new.deviceName)
            known[peer, default: .init()].name = cleanName(new.deviceName)
            if !isLimited, new.highest > old.highest { passOnHighest(new.highest, from: conn) }
            if old.mode != new.mode || old.deviceName != new.deviceName { hub.send(.changed) }
            if old.mode != new.mode, new.mode == Mode.auto.rawValue { bringUpToDate(conn) }
            return
        }
        guard conn.stage == .greeting, new.protocolVersion == NetworkProtocol.version else { return drop(conn) }
        if !conn.isDialled {
            // Two devices that call each other at the same time keep the call of the one with the greater key.
            if key > peer, conns.values.contains(where: { $0 !== conn && $0.peer == peer && $0.isDialled && $0.stage == .greeting }) {
                conn.wire.send(.error("busy", "already calling you"))
                return drop(conn)
            }
            var calls = calls[peer] ?? []
            if calls.contains(where: { $0.run == new.run && new.seq <= $0.seq }) { return drop(conn) }
            // Run A, then B, then A again: two machines with one key.
            if let last = calls.last, last.run != new.run, calls.contains(where: { $0.run == new.run }) {
                hub.send(.cloned(name: name(of: peer)))
                return drop(conn)
            }
            calls.removeAll { $0.run == new.run }
            calls.append((new.run, new.seq))
            self.calls[peer] = calls.suffix(4)
            conn.wire.send(hello)
        }
        for other in conns.values where other !== conn && other.peer == peer && other.stage != .pairing { drop(other) }
        connected(conn, new, isLimited)
    }

    private func connected(_ conn: Conn, _ hello: Hello, _ isLimited: Bool) {
        let (now, wall, peer) = (Clock.running, Clock.wall, conn.peer)
        let skew = Int64(clamping: hello.now).subtractingReportingOverflow(Int64(wall)).partialValue
        if skew.magnitude > 120_000 { hub.send(.wrongClock(name: cleanName(hello.deviceName), by: skew)) }
        var device = known[peer] ?? .init()
        (device.name, device.os, device.seen) = (cleanName(hello.deviceName), cleanName(hello.os), wall)
        known[peer] = device
        dials[peer] = nil
        lastContact = now
        conn.stage = .up
        conn.hello = hello
        let theirs = isLimited ? nil : hello.current
        if let theirs, let held {
            order.raised(theirs.id, to: theirs.stamp)
            if held.clip.id == theirs.id, theirs.stamp <= ClipOrder.maxStamp { self.held?.clip.header.stamp = max(held.clip.header.stamp, theirs.stamp) }
        }
        if let raised = order.settle(theirs, now) {
            held?.clip.header.stamp = raised
            greetAgain()
        } else if !isLimited { passOnHighest(hello.highest, from: conn) }
        save()
        shareAddresses(only: conn)
        introduce(peer)
        bringUpToDate(conn)
        withFiles(peer) { files, _ in files.attached(conn.wire) }
        hub.send(.changed)
    }

    private func passOnHighest(_ highest: UInt64, from: Conn) {
        let up = conns.values.filter { $0.stage == .up }
        if up.contains(where: { $0 !== from && $0.hello.highest < highest }) { greetAgain(except: from) }
        for conn in up { conn.hello.highest = max(conn.hello.highest, highest) }
    }

    /// Devices that share only other networks with us don't get the clip, but copies made there must beat it here.
    func tellOtherNetworks(than net: Hash, _ stamp: UInt64) {
        for conn in conns.values where conn.stage == .up && conn.hello.highest < stamp {
            conn.hello.highest = stamp
            if !conn.nets.contains(net) { conn.wire.send(hello) }
        }
    }

    // MARK: - Addresses

    private func shareAddresses(only: Conn? = nil, except: Conn? = nil) {
        let mine = Peer(endpoints: addresses.prefix(6).map { Addresses.endpoint($0, port) }, key: key.description, name: myName, os: configuration.os, seen: Clock.wall)
        for conn in conns.values where conn.stage == .up && conn !== except && (only == nil || conn === only) {
            var peers = [mine]
            if !isLimited(conn.peer), !isLimited(key) {
                for other in Set(conn.nets.compactMap(network).flatMap(\.members.keys)) where other != conn.peer && other != key {
                    guard let device = known[other], !device.endpoints.isEmpty else { continue }
                    peers.append(Peer(endpoints: device.endpoints, key: other.description, name: device.name, os: device.os, seen: device.seen))
                }
            }
            // In pieces: a header has a limit.
            for start in stride(from: 0, to: peers.count, by: 16) { conn.wire.send(.peers(Peers(peers: Array(peers[start..<min(start + 16, peers.count)])))) }
        }
    }

    /// Tells the others where a device is that has just connected. They got our list before it was on it, and without Bonjour they have nobody
    /// else to ask.
    private func introduce(_ peer: DeviceKey) {
        guard !isLimited(key), let device = known[peer], !device.endpoints.isEmpty else { return }
        let card = Peer(endpoints: device.endpoints, key: peer.description, name: device.name, os: device.os, seen: device.seen)
        for conn in conns.values where conn.stage == .up && conn.peer != peer && !isLimited(conn.peer) {
            if conn.nets.contains(where: { network($0)?.members[peer] != nil }) { conn.wire.send(.peers(Peers(peers: [card]))) }
        }
    }

    private func learnAddresses(_ conn: Conn, _ news: Peers) {
        let members = members()
        let isLimited = isLimited(conn.peer)
        var isFirst = false
        for peer in news.peers.prefix(64) {
            guard let other = DeviceKey(peer.key), other != key, members[other] != nil else { continue }
            // A limited device has no say about others.
            if isLimited, other != conn.peer { continue }
            var device = known[other] ?? .init()
            // A device knows best about itself; others only fill in what is newer.
            if other != conn.peer, !device.endpoints.isEmpty, device.seen >= peer.seen { continue }
            let new = peer.endpoints.filter { $0.port != 0 && !$0.host.isEmpty && $0.host.utf8.count < 256 }.prefix(8)
            if device.endpoints.isEmpty, !new.isEmpty { isFirst = true }
            device.endpoints = Array((new + device.endpoints.filter { !new.contains($0) }).prefix(8))
            if device.name.isEmpty { device.name = cleanName(peer.name) }
            known[other] = device
        }
        save()
        // Those who connected a moment ago got our list without it, and without Bonjour they have nobody else to ask. Only the first time, so it
        // comes to an end.
        if isFirst { shareAddresses(except: conn) }
    }

    // MARK: - Closing

    /// Hangs up, after what has been sent already.
    func drop(_ conn: Conn) {
        conn.wire.close()
        closed(conn)
    }

    func closed(_ conn: Conn) {
        guard conns[conn.wire.id] != nil else { return }
        if conn.stage == .pairing { return pairingFailed(conn, .lost, tell: false) }
        conns[conn.wire.id] = nil
        fetchElsewhere(conn.wire.id)
        hurry()
        guard conn.stage == .up else {
            // Refused, or something is wrong there.
            if conn.isDialled, isCalled(conn.peer) { delay(conn.peer, atLeast: 2_000, atMost: 60_000) }
            return
        }
        known[conn.peer]?.seen = Clock.wall
        // It may have been dead for long while we slept.
        lastContact = max(lastContact, conn.wire.heard)
        asked.remove(conn.peer)
        files[conn.peer]?.detached()
        hub.send(.changed)
    }

    // MARK: - Time

    private static let shortTick: UInt64 = 500
    private static let longTick: UInt64 = 5_000

    /// Looks after things every half second while something is going on, and rarely when all is quiet, for the battery's sake.
    func hurry() {
        guard !isStopped, timer == nil || isIdle else { return }
        schedule(isIdle: false)
    }

    private func schedule(isIdle: Bool) {
        self.isIdle = isIdle
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = Int(isIdle ? Self.longTick : Self.shortTick)
        timer.schedule(deadline: .now() + .milliseconds(interval), repeating: .milliseconds(interval), leeway: .milliseconds(interval / 5))
        timer.setEventHandler { [weak self] in self?.assumeIsolated { $0.tick() } }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        let now = Clock.running
        // Nobody told us that we slept, but the clock did.
        if now.less(lastTick) > 30_000 { wake() }
        lastTick = now

        if let window, now > window.until {
            if let pairing, let conn = conns[pairing] { pairingFailed(conn, .expired, tell: true) }
            closeWindow()
        }
        for conn in conns.values {
            let age = now.less(conn.opened)
            switch conn.stage {
            case _ where conn.wire.hangs: drop(conn)
            case .up where now.less(conn.wire.heard) > 120_000: drop(conn)
            case .up where conn.probed != 0 && now.less(conn.probed) > 3_000:
                if conn.wire.heard < conn.probed { drop(conn) } else { conn.probed = 0 }
            case .up where now.less(conn.pinged) >= 45_000:
                conn.pinged = now
                conn.wire.send(.ping(Ping(t: Clock.wall)))
            case .up: break
            case .pairing where conn.pairing?.isReady == true: if age > 300_000 { pairingFailed(conn, .expired, tell: true) }
            case .pairing: if age > 15_000 { pairingFailed(conn, .lost, tell: true) }
            default: if age > 15_000 { drop(conn) }
            }
        }
        if holdUntil != 0, now >= holdUntil {
            holdUntil = 0
            if let held, now.less(held.at) < NetworkProtocol.freshness { sendHeld() }
        }
        if let fetch, now.less(fetch.heard) > 60_000 { self.fetch = nil }
        if configuration.discovers, browser == nil, now >= browserRetry { browse() }
        if listener == nil, now >= listenerRetry.at { Task { await listenAgain() } }
        if now.less(addressesChecked) >= 4_500 {
            addressesChecked = now
            let new = ownAddresses()
            if new != addresses {
                addresses = new
                shareAddresses()
                callSoon()
            }
        }
        if now >= asleepUntil {
            callFound(now)
            callMembers(now)
        }

        let isQuiet = window == nil && joining == nil && pairing == nil && holdUntil == 0 && fetch == nil && listener != nil
            && conns.values.allSatisfy { $0.stage == .up && $0.probed == 0 }
            && !dials.contains { key, dial in
                !dial.isAsleep && dial.next <= now + Self.longTick && !isOff(key) && !conns.values.contains { $0.peer == key }
            }
        if isQuiet != isIdle { schedule(isIdle: isQuiet) }
    }
}
