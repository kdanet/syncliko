import Foundation
import Testing
@testable import SynclikoNetwork

let repository = (0..<6).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }

struct Missing: Error, CustomStringConvertible { let description: String }

/// What happened, in order. Each wait goes on where the last one stopped.
actor EventLog<Event: Sendable> {
    private var events: [Event] = []
    private var at = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func add(_ event: Event) {
        events.append(event)
        poke()
    }

    private func poke() {
        waiter?.resume()
        waiter = nil
    }

    func wait<T: Sendable>(_ what: String, seconds: Int = 60, _ match: @Sendable (Event) throws -> T?) async throws -> T {
        let deadline = ContinuousClock.now + .seconds(seconds)
        let alarm = Task {
            try await Task.sleep(until: deadline)
            poke()
        }
        defer { alarm.cancel() }
        while true {
            while at < events.count {
                at += 1
                if let found = try match(events[at - 1]) { return found }
            }
            if ContinuousClock.now >= deadline { throw Missing(description: "no \(what)") }
            await withCheckedContinuation { waiter = $0 }
        }
    }
}

/// A device of our own on 127.0.0.1, without Bonjour.
final class TestDevice: Sendable {
    typealias Event = NetworkNode.Event
    let node: NetworkNode
    let log = EventLog<Event>()
    let configuration: NetworkNode.Configuration
    let folder: URL
    var key: DeviceKey { node.key }

    /// With `networks` it was in them before it was started; `known` is what it remembers of others.
    init(_ name: String, headless: Bool = false, identity: NetworkIdentity? = nil, networks: [DeviceNetwork] = [], known: [DeviceKey: SavedState.Known] = [:], keep: (@Sendable (URL, String) throws -> URL)? = nil) async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-\(UUID().uuidString)")
        var c = NetworkNode.Configuration(
            identity: try identity ?? .generate(), store: NetworkFileStore(folder.appending(path: "state.json")), name: name, version: "0", received: folder.appending(path: "received")
        )
        (c.os, c.isHeadless, c.port, c.bind, c.discovers, c.keep) = ("test", headless, 0, "127.0.0.1", false, keep)
        configuration = c
        if !networks.isEmpty {
            try c.store.save(JSONEncoder().encode(SavedState(
                owner: c.identity.key.description,
                networks: networks.map { .init(id: $0.id.description, statements: $0.statements.map { [b64($0.bytes), b64($0.signature)] }) },
                devices: Dictionary(uniqueKeysWithValues: known.map { ($0.key.description, $0.value) })
            )))
        }
        node = try await NetworkNode.start(c)
        follow()
    }

    /// The same device after a restart, on the port it remembers.
    init(restarted old: TestDevice) async throws {
        folder = old.folder
        var c = old.configuration
        c.port = nil
        configuration = c
        node = try await NetworkNode.start(c)
        follow()
    }

    private func follow() {
        let (events, log) = (node.events(), log)
        Task { for await event in events { await log.add(event) } }
    }

    func stop() async {
        await node.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    func until(_ what: String, seconds: Int = 60, _ check: @Sendable (NetworkNode.Status) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if check(await node.status()) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Missing(description: "not \(what): \(await node.status())")
    }

    func sees(_ n: Int) async throws {
        try await until("connected to \(n)") { $0.devices.count { if case .connected = $0.link { true } else { false } } == n }
    }

    @discardableResult func copy(_ text: String) async -> Int { await node.copy(.text(text)) }

    func gets(_ text: String) async throws {
        try await log.wait("clip \(text)") { if case .clip(let clip, _, apply: true) = $0, clip.text == text { () } else { nil } }
    }

    func getsImage() async throws -> NetworkClip {
        try await log.wait("image") { if case .clip(let clip, _, apply: true) = $0, clip.kind == "image" { clip } else { nil } }
    }

    func file() async throws -> URL? {
        try await log.wait("a file") { event -> URL?? in
            guard case .file(let transfer) = event else { return nil }
            switch transfer.state {
            case .done(let url): return .some(url)
            case .failed(let why): throw why
            default: return nil
            }
        }
    }

    func digits() async throws -> String {
        try await log.wait("digits") {
            if case .pairingFailed(let why) = $0 { throw why }
            return if case .compare(let digits, _, _, _, _, _) = $0 { digits } else { nil }
        }
    }

    func paired() async throws {
        try await log.wait("pairing") {
            if case .pairingFailed(let why) = $0 { throw why }
            return if case .paired = $0 { () } else { nil }
        }
    }

    func failure() async throws -> PairingFailure { try await log.wait("a refusal") { if case .pairingFailed(let why) = $0 { why } else { nil } } }
}

func pair(_ inviter: TestDevice, _ joiner: TestDevice) async throws {
    await joiner.node.join(.invite(try await inviter.node.openPairing().url))
    // The joining one first: only it hears why, should it fail.
    let (b, a) = try await (joiner.digits(), inviter.digits())
    #expect(a == b)
    await inviter.node.answer(true)
    await joiner.node.answer(true)
    try await inviter.paired()
    try await joiner.paired()
}

func image(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 >> 3) }) }
