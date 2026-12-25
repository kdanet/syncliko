import Foundation

/// Copies on their way (§7, §8).
extension NetworkNode {
    // MARK: - Commands

    /// A copy made here whose content hasn't been read yet.
    public struct Unread: Sendable {
        let id: String
        let at: UInt64
        let before: ClipOrder
        let held: Held?
    }

    /// Something was copied here, `ago` before now. It has its place in the order from this moment, so what others copied earlier doesn't win
    /// over it. Reading and converting may take a while, or wait until somebody is there to receive it: `copy` it `as` the result then.
    public func copied(ago: Duration = .zero) -> Unread {
        let at = Clock.running.less(UInt64(max(0, ago / .milliseconds(1))))
        let unread = Unread(id: b64(randomData(16)), at: at, before: order, held: held)
        _ = order.copied(unread.id, origin: key.description, wall: Clock.wall, running: at)
        // What was there before is out of date.
        held = nil
        return unread
    }

    /// It was nothing new: what was current before is so again, unless something else came meanwhile.
    public func takeBack(_ unread: Unread) {
        guard isCurrent(unread.id) else { return }
        order.takeBack(to: unread.before)
        held = unread.held
    }

    /// Whether nothing newer was copied here or came from elsewhere. An event about a clip may be out of date when the app gets to it.
    public func isCurrent(_ id: String) -> Bool { order.stamp(of: id) != nil }

    /// Sends a copy made here. With `only` it goes to these devices alone, and never to those in `except`. Returns to how many it went.
    /// Nothing happens if it was copied `as` one that isn't current any more.
    @discardableResult
    public func copy(_ clip: NetworkClip, as unread: Unread? = nil, only: [DeviceKey] = [], except: [DeviceKey] = []) -> Int {
        guard clip.content.count <= NetworkProtocol.maxClipSize else { return 0 }
        let at = unread?.at ?? Clock.running
        var clip = clip
        clip.header.origin = key.description
        clip.header.only = only.isEmpty ? nil : only.map(\.description)
        if let unread {
            guard let stamp = order.stamp(of: unread.id) else { return 0 }
            (clip.header.id, clip.header.stamp) = (unread.id, stamp)
        } else { clip.header.stamp = order.copied(clip.id, origin: clip.header.origin, wall: Clock.wall, running: at) }
        clip.header.to = except.map(\.short)
        note(clip.id)
        hold(Held(clip: clip, nets: myNetworks.map(\.id), at: at, isOwn: true))
        let count = sendHeld()
        save()
        return count
    }

    /// What was copied last, here or elsewhere.
    public func current() -> NetworkClip? { held?.clip }

    /// Asks the others for the clipboard; it comes as `Event.clip`. False if nobody is connected.
    public func ask() -> Bool {
        let full = conns.values.filter { $0.stage == .up && !isLimited($0.peer) }
        for conn in full { conn.wire.send(.askClip(AskClip())) }
        return !full.isEmpty
    }

    /// The answer to `Event.asked`.
    public func give(_ other: DeviceKey, _ yes: Bool) {
        asked.remove(other)
        guard let conn = up(other) else { return }
        guard yes, let held else { return conn.wire.send(.error("rejected", yes ? "nothing copied yet" : "declined")) }
        guard let net = conn.nets.first(where: held.nets.contains) else { return conn.wire.send(.error("rejected", "nothing copied in this network")) }
        var clip = held.clip
        (clip.header.id, clip.header.net, clip.header.only, clip.header.to) = (b64(randomData(16)), net.description, [other.description], [])
        // Asked for on purpose, so its age doesn't matter.
        conn.wire.send(clip.header, clip.content, at: Clock.running)
        keep(clip, [net])
    }

    func askedForClip(_ conn: Conn) {
        // Paused, nothing leaves without a person's OK.
        if !isLimited(conn.peer) { mode == .paused ? conn.wire.send(.error("rejected", "paused")) : give(conn.peer, true) } else if asked.insert(conn.peer).inserted { hub.send(.asked(conn.peer, name: name(of: conn.peer))) }
    }

    // MARK: - Sending

    /// Our current copy, if it's fresh and the device doesn't have it.
    func bringUpToDate(_ conn: Conn) {
        guard conn.stage == .up, let held, conn.hello.current?.id != held.clip.id, Clock.running.less(held.at) <= NetworkProtocol.freshness, held.clip.header.only == nil else { return }
        sendHeld(only: conn)
    }

    /// Whether `conn` gets a clip of `net` from us directly.
    private func wants(_ conn: Conn, _ net: Hash, _ header: ClipHeader) -> Bool {
        guard conn.stage == .up, conn.nets.contains(net), conn.hello.mode != Mode.paused.rawValue else { return false }
        let key = conn.peer.description
        let isMeant = header.only.map { $0.contains(key) } ?? (conn.hello.mode == Mode.auto.rawValue && role(net, conn.peer) == .full)
        return isMeant && key != header.origin && !header.to.contains(conn.peer.short)
    }

    /// Sends the current clip to everybody who lacks it, or to one device. Returns to how many.
    @discardableResult
    func sendHeld(only: Conn? = nil) -> Int {
        guard let held, mode != .paused else { return 0 }
        if held.isOwn, held.clip.header.only == nil, Clock.running < holdUntil { return 0 }
        var sent: Set<DeviceKey> = []
        for net in held.nets {
            var header = held.clip.header
            if only != nil { header.to = [] }
            let takers = conns.values.filter { (only == nil || $0 === only) && !sent.contains($0.peer) && wants($0, net, header) }
            if takers.isEmpty { continue }
            header.net = net.description
            // Whoever is switched off here shouldn't get it from somebody else either.
            let off = held.isOwn ? known.filter(\.value.off).keys.map(\.short) : []
            header.to = Set(header.to + [key.short] + takers.map(\.peer.short) + off).sorted()
            for conn in takers {
                conn.wire.send(header, held.clip.content, at: held.at)
                sent.insert(conn.peer)
            }
        }
        return sent.count
    }

    /// Somebody asks for the content of a big clip.
    func wanted(_ want: At, _ conn: Conn) {
        // Only for those it is meant for, and only in a network it was shared in: everybody hears the id of our current copy.
        guard let clip = kept.last(where: { $0.clip.id == want.id && mayHave($0.clip, $0.nets, conn) })?.clip else {
            return conn.wire.send(.error("gone", want.id))
        }
        conn.wire.stream(want.id, clip.content, from: Int(clamping: want.offset))
    }

    private func mayHave(_ clip: NetworkClip, _ nets: [Hash], _ conn: Conn) -> Bool {
        nets.contains { net in
            guard conn.nets.contains(net), let role = role(net, conn.peer) else { return false }
            return clip.header.only?.contains(conn.peer.description) ?? (role == .full)
        }
    }

    // MARK: - Receiving

    func received(_ header: ClipHeader, _ first: Data, _ conn: Conn) {
        let now = Clock.running
        guard let net = Hash(header.net), conn.nets.contains(net), mode != .paused,
              header.size <= UInt64(NetworkProtocol.maxClipSize), !header.id.isEmpty, header.id.utf8.count <= 64
        else { return }
        // What a limited device claims about its place in the order counts for nothing.
        let stamp = role(net, conn.peer) == .full ? header.stamp : 0
        if !order.learn(stamp) { return drop(conn) }
        tellOtherNetworks(than: net, stamp)
        if seen.contains(header.id) || header.origin == key.description {
            order.raised(header.id, to: stamp)
            return conn.wire.send(.ack(Ack(device: key.description, id: header.id)))
        }
        if let only = header.only, !only.contains(key.description) { return }
        if let fetch, fetch.header.id == header.id {
            if fetch.conn != conn.wire.id, !fetch.others.contains(conn.wire.id) { self.fetch!.others.append(conn.wire.id) }
            return
        }
        let at = now.less(header.age)
        if first.count == header.size { return complete(header, first, at, conn) }
        // A big one: only one device sends the content, and only the newest copy matters.
        if first.isEmpty, fetch.map({ $0.stamp < stamp || now.less($0.heard) > 30_000 }) ?? true {
            conn.wire.send(.want(At(id: header.id, offset: 0)))
            fetch = Fetch(header: header, stamp: stamp, conn: conn.wire.id, at: at, heard: now)
        }
    }

    func received(_ at: At, _ data: Data, _ conn: Conn) {
        // `fetch` is changed in place: another reference to it would copy all of it for every piece.
        guard fetch?.header.id == at.id, fetch?.conn == conn.wire.id, let size = fetch?.header.size, let have = fetch?.data.count else { return }
        guard at.offset == have, have + data.count <= size else { return fetch = nil }
        fetch!.data.append(data)
        fetch!.heard = Clock.running
        guard have + data.count == size, let whole = fetch else { return }
        fetch = nil
        complete(whole.header, whole.data, whole.at, conn)
    }

    /// Whoever was sending a big clip can't go on: ask the next one that has it for the rest.
    func fetchElsewhere(_ gone: Int) {
        guard fetch != nil else { return }
        fetch!.others.removeAll { $0 == gone || conns[$0]?.stage != .up }
        guard fetch!.conn == gone else { return }
        guard let next = fetch!.others.first, let conn = conns[next] else { return fetch = nil }
        fetch!.others.removeFirst()
        fetch!.conn = next
        fetch!.heard = Clock.running
        conn.wire.send(.want(At(id: fetch!.header.id, offset: UInt64(fetch!.data.count))))
    }

    private func complete(_ header: ClipHeader, _ content: Data, _ at: UInt64, _ conn: Conn) {
        guard hex(Hash.of(content).data) == header.sha256 else { return conn.wire.send(.error("hashMismatch", header.id)) }
        // Received and verified, not "on the clipboard".
        conn.wire.send(.ack(Ack(device: key.description, id: header.id)))
        note(header.id)
        // It may have been put out of this network while we fetched.
        guard let net = Hash(header.net), let role = role(net, conn.peer) else { return }
        let clip = NetworkClip(header: header, content: content)
        // Not kept: nobody will ask us for it, and it would push out what others still fetch.
        if role != .full { return hub.send(.offered(clip, from: name(of: conn.peer))) }
        let origin = DeviceKey(header.origin).flatMap { members()[$0] == nil ? nil : $0 } ?? conn.peer
        // Not from a device that is switched off here, by whatever way it came.
        if isOff(origin) { return }
        let now = Clock.running
        let age = now.less(at)
        let isNewest = order.received(header.stamp, origin: header.origin, id: header.id, age: age, running: now)
        let apply = isNewest && age < NetworkProtocol.freshness
        hub.send(.clip(clip, from: name(of: origin), apply: apply))
        guard apply else { return }
        hold(Held(clip: clip, nets: [net], at: at, isOwn: false))
        // Limited devices don't pass anything on.
        if header.only == nil, self.role(net, key) == .full { sendHeld() }
    }

    // MARK: - Remembering

    private func hold(_ new: Held) {
        keep(new.clip, new.nets)
        held = new
    }

    /// Some of the last ones, for whoever still wants their content.
    private func keep(_ clip: NetworkClip, _ nets: [Hash]) {
        kept.append((clip, nets))
        if kept.count > 3 { kept.removeFirst() }
    }

    private func note(_ id: String) {
        seen.append(id)
        if seen.count > 128 { seen.removeFirst() }
    }
}
