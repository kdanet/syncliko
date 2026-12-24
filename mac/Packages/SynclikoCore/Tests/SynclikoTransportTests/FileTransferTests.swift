import Foundation
import Synchronization
import Testing
import SynclikoProtocol
@testable import SynclikoTransport

/// A directory for one test, with files of random bytes to send.
final class Sandbox: Sendable {
    let root = FileManager.default.temporaryDirectory.appending(path: "syncliko-tests-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }

    deinit { try? FileManager.default.removeItem(at: root) }

    func file(_ name: String, size: Int, deleteWhenDone: Bool = false) throws -> OutgoingFile {
        let url = root.appending(path: "\(UUID().uuidString)-\(name)")
        try Self.random(size).write(to: url)
        return OutgoingFile(name: name, mime: "application/octet-stream", url: url, deleteWhenDone: deleteWhenDone)
    }

    static func random(_ size: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { if size > 0 { arc4random_buf($0.baseAddress!, size) } }
        return data
    }
}

/// What one side's UI would see, with a way to act at a given moment: `onEvent` runs on the side's queue, before the transfer goes on.
final class FileLog: Sendable {
    let events = Recorder<FileTransfer>()
    private let hook = Mutex<(@Sendable (FileTransfer) -> Void)?>(nil)

    func record(_ transfer: FileTransfer) {
        events.record(transfer)
        hook.withLock { $0 }?(transfer)
    }

    func onEvent(_ body: (@Sendable (FileTransfer) -> Void)?) { hook.withLock { $0 = body } }

    /// Runs `body` once, when `id` has moved at least `bytes`.
    func whenMoved(_ id: String, past bytes: Int, _ body: @escaping @Sendable () -> Void) {
        let isDone = Atomic(false)
        onEvent { if $0.id == id, $0.state == .moving, $0.bytes >= bytes, !isDone.exchange(true, ordering: .relaxed) { body() } }
    }

    func last(_ id: String) -> FileTransfer? { events.all.last { $0.id == id } }

    /// Waits until the last thing known about `id` matches.
    @discardableResult
    func wait(_ id: String, timeout: TimeInterval = 20, sourceLocation: SourceLocation = #_sourceLocation, _ match: (FileTransfer.State) -> Bool) async throws -> FileTransfer {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let last = last(id), match(last.state) { return last }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out; last: \(String(describing: last(id)))", sourceLocation: sourceLocation)
        throw Recorder<FileTransfer>.TimeoutError()
    }

    @discardableResult
    func finished(_ id: String, sourceLocation: SourceLocation = #_sourceLocation) async throws -> URL? {
        let transfer = try await wait(id, sourceLocation: sourceLocation) { if case .finished = $0 { true } else { false } }
        return if case .finished(let url) = transfer.state { url } else { nil }
    }
}

enum Side: CaseIterable, Sendable {
    case mac, phone
    var other: Side { self == .mac ? .phone : .mac }
}

/// A Mac and a phone that take files, over real TLS on localhost.
final class FilePair: @unchecked Sendable {
    static let macIdentity = try! TLSIdentity.generate(commonName: "Test Mac")
    static let phoneIdentity = try! TLSIdentity.generate(commonName: "Test Phone")
    static let macHello = Hello(deviceId: "mac-1", deviceName: "Test Mac", platform: .macos, appVersion: "test")
    static let phoneHello = Hello(deviceId: "android-1", deviceName: "Test Phone", platform: .android, appVersion: "test")

    let sandbox: Sandbox
    let logs: [Side: FileLog] = [.mac: FileLog(), .phone: FileLog()]
    let macEvents = Recorder<SyncServer.Event>(), phoneEvents = Recorder<SyncSession.Event>()
    /// Called when a side receives a clip.
    let onClip = Mutex<(@Sendable (Side, Clip) -> Void)?>(nil)
    private var handlings: [Side: FileHandling] = [:]
    private(set) var server: SyncServer!
    private(set) var client: SyncClient!
    private(set) var port: UInt16 = 0

    /// `adjust` may change how a side handles its files, or make it a side without the feature by returning nil.
    init(adjust: (Side, FileHandling) -> FileHandling? = { $1 }) async throws {
        sandbox = try Sandbox()
        for side in Side.allCases {
            let received = received(by: side)
            try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
            var handling = FileHandling(folder: partials(of: side)) { temporary, offer in
                let place = received.appending(path: offer.name)
                try FileManager.default.moveItem(at: temporary, to: place)
                return place
            }
            handling.limits.progressInterval = 0
            handlings[side] = adjust(side, handling)
        }
        startPhone()
        try await startMac()
    }

    deinit {
        client.close()
        server.stop()
    }

    func received(by side: Side) -> URL { sandbox.root.appending(path: "\(side)-received") }
    func partials(of side: Side) -> URL { sandbox.root.appending(path: "\(side)-partials") }
    func log(_ side: Side) -> FileLog { logs[side]! }

    /// Unfinished files `side` has on its disk.
    func partialSizes(of side: Side) -> [Int] {
        let files = (try? FileManager.default.contentsOfDirectory(at: partials(of: side), includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.map { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
    }

    /// Also as if Syncliko was quit and opened again.
    func startMac() async throws {
        let events = Recorder<SyncServer.Event>(), macEvents = macEvents, log = log(.mac)
        let configuration = SyncServer.Configuration(identity: Self.macIdentity, hello: Self.macHello, preferredPort: 0, files: handlings[.mac])
        server = SyncServer(configuration: configuration) { [weak self] event in
            events.record(event)
            macEvents.record(event)
            if case .file(let transfer, _) = event { log.record(transfer) }
            if case .clipReceived(let clip, _) = event { self?.onClip.withLock { $0 }?(.mac, clip) }
        }
        server.start(trustedFingerprints: [Self.phoneIdentity.fingerprint])
        port = try await events.wait { if case .listening(let port) = $0 { port } else { nil } }
    }

    func startPhone() {
        let log = log(.phone)
        client = SyncClient(identity: Self.phoneIdentity, hello: Self.phoneHello, files: handlings[.phone]) { log.record($0) }
    }

    /// Opens a connection, whether or not there is one already.
    func connect() async throws {
        let before = connections
        let phoneEvents = phoneEvents
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: Self.macIdentity.fingerprint) { [weak self] event in
            phoneEvents.record(event)
            if case .clip(let clip) = event { self?.onClip.withLock { $0 }?(.phone, clip) }
        }
        try await eventually { self.connections > before }
    }

    private var connections: Int { macEvents.all.count { if case .peerConnected = $0 { true } else { false } } }

    func disconnect() async throws {
        let before = disconnections
        client.close()
        try await eventually { self.disconnections > before }
    }

    /// Waits for a connection that was closed by something else.
    func disconnected(times: Int = 1) async throws { try await eventually { self.disconnections >= times } }

    private var disconnections: Int { macEvents.all.count { if case .peerDisconnected = $0 { true } else { false } } }

    func send(_ file: OutgoingFile, from side: Side) {
        if side == .mac { server.sendFile(file, to: Self.phoneIdentity.fingerprint) } else { client.sendFile(file) }
    }

    func cancel(_ id: String, on side: Side) {
        if side == .mac { server.cancelFile(id, with: Self.phoneIdentity.fingerprint) } else { client.cancelFile(id) }
    }

    func setPaused(_ paused: Bool, on side: Side) {
        if side == .mac { server.setPaused(paused) } else { client.setPaused(paused) }
    }

    func send(_ clip: Clip, from side: Side) {
        if side == .mac { server.broadcast(clip) } else { client.send(clip) }
    }
}

func eventually(timeout: TimeInterval = 10, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else {
            Issue.record("timed out", sourceLocation: sourceLocation)
            throw Recorder<Int>.TimeoutError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Lets what shouldn't happen happen.
func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

private let megabyte = 1_048_576
private let bigSize = 60 * megabyte + 12_345

/// Files between two real sides, in both directions.
@Suite(.serialized) struct FileTransferTests {
    @Test(arguments: Side.allCases, [0, 1, SynclikoProtocol.chunkSize, SynclikoProtocol.chunkSize + 1, bigSize])
    func arrives(from sender: Side, size: Int) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("photo.jpg", size: size)
        pair.send(file, from: sender)
        #expect(try await pair.log(sender).finished(file.id) == nil)
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(place.lastPathComponent == "photo.jpg")
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
        for side in Side.allCases {
            let last = try #require(pair.log(side).last(file.id))
            #expect(last.size == size && last.bytes == size)
            #expect(last.direction == (side == sender ? .sending : .receiving))
        }
        #expect(pair.partialSizes(of: sender.other).isEmpty)
        #expect(FileManager.default.fileExists(atPath: file.url.path))
    }

    @Test(arguments: Side.allCases)
    func queuedFilesGoOneByOne(from sender: Side) async throws {
        let pair = try await FilePair()
        let files = try (1...5).map { try pair.sandbox.file("\($0).bin", size: $0 * 700_000) }
        for file in files { pair.send(file, from: sender) }
        for file in files { try await pair.log(sender).wait(file.id) { $0 == .waiting } }
        try await pair.connect()
        for file in files {
            let place = try #require(try await pair.log(sender.other).finished(file.id))
            #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
            try await pair.log(sender).finished(file.id)
        }
        // Each one began only after the one before it was through.
        let moves = pair.log(sender.other).events.all.map(\.name)
        #expect(moves == moves.sorted())
    }

    @Test func bothDirectionsAtOnce() async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let files = try Side.allCases.map { ($0, try pair.sandbox.file("\($0).bin", size: bigSize)) }
        for (side, file) in files { pair.send(file, from: side) }
        for (side, file) in files {
            let place = try #require(try await pair.log(side.other).finished(file.id))
            #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
            try await pair.log(side).finished(file.id)
        }
    }

    @Test(arguments: Side.allCases)
    func clipOvertakesABigFile(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        let clip = Clip.text("quick", origin: "x")
        let sentAt = Mutex(0), receivedAt = Mutex(0)
        pair.log(sender).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in
            sentAt.withLock { $0 = pair.log(sender).last(file.id)!.bytes }
            pair.send(clip, from: sender)
        }
        pair.onClip.withLock { $0 = { [unowned pair] side, _ in receivedAt.withLock { $0 = pair.log(side).last(file.id)!.bytes } } }
        pair.send(file, from: sender)
        try await pair.log(sender.other).finished(file.id)
        // It waited for no more than what was already under way.
        let behind = receivedAt.withLock { $0 } - sentAt.withLock { $0 }
        #expect(receivedAt.withLock { $0 } > 0)
        #expect(behind <= SynclikoProtocol.fileWindow, "\(behind)")
    }

    @Test(arguments: Side.allCases)
    func goesOnAfterALostConnection(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        pair.log(sender).whenMoved(file.id, past: 20 * megabyte) { [unowned pair] in pair.client.close() }
        pair.send(file, from: sender)
        try await pair.disconnected()
        for side in Side.allCases { try await pair.log(side).wait(file.id) { $0 == .waiting } }
        let before = pair.log(sender).events.all.count
        try await pair.connect()
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
        try await pair.log(sender).finished(file.id)
        // It started where it stopped, not over again.
        let resumed = try #require(pair.log(sender).events.all.dropFirst(before).first { $0.state == .moving })
        #expect(resumed.bytes >= 20 * megabyte && resumed.bytes <= 23 * megabyte, "\(resumed.bytes)")
    }

    /// The phone switched networks: its new connection is up before the Mac noticed that the old one is dead.
    @Test(arguments: Side.allCases)
    func goesOnWhenAConnectionReplacesAnother(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        let isMoving = Atomic(false)
        pair.log(sender).whenMoved(file.id, past: 10 * megabyte) { isMoving.store(true, ordering: .relaxed) }
        pair.send(file, from: sender)
        try await eventually { isMoving.load(ordering: .relaxed) }
        try await pair.connect()
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
        try await pair.log(sender).finished(file.id)
    }

    @Test(arguments: Side.allCases)
    func startsOverWhenTheReceiverWasRestarted(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        pair.log(sender).whenMoved(file.id, past: 10 * megabyte) { [unowned pair] in pair.client.close() }
        pair.send(file, from: sender)
        try await pair.log(sender).wait(file.id) { $0 == .waiting }
        try await pair.disconnected()
        try await eventually { !pair.partialSizes(of: sender.other).isEmpty }
        if sender == .phone {
            // A crash leaves the partial file behind, unlike `stop()`; the next start cleans up.
            let leftover = pair.partials(of: .mac).appending(path: "crashed.\(PartialFile.pathExtension)")
            pair.server.stop()
            try await eventually { pair.partialSizes(of: .mac).isEmpty }
            try Data(count: 5).write(to: leftover)
            try await pair.startMac()
        } else {
            pair.startPhone()
        }
        #expect(pair.partialSizes(of: sender.other).isEmpty)
        try await pair.connect()
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
        try await pair.log(sender).finished(file.id)
    }

    // MARK: Cancelling

    @Test(arguments: Side.allCases, Side.allCases)
    func cancelWhileMoving(from sender: Side, on canceller: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize), next = try pair.sandbox.file("next.bin", size: 1000)
        pair.log(canceller).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in pair.cancel(file.id, on: canceller) }
        pair.send(file, from: sender)
        pair.send(next, from: sender)
        // The other side is told, and the next file follows.
        try await pair.log(canceller.other).wait(file.id) { $0 == .failed(.cancelled) }
        try await pair.log(sender.other).finished(next.id)
        try await pair.log(sender).finished(next.id)
        // Here it just disappears.
        #expect(pair.log(canceller).last(file.id)?.state == .moving)
        #expect(pair.partialSizes(of: sender.other).isEmpty)
    }

    @Test(arguments: Side.allCases)
    func cancelInTheQueue(from sender: Side) async throws {
        let pair = try await FilePair()
        let files = try (1...3).map { try pair.sandbox.file("\($0).bin", size: 1000, deleteWhenDone: $0 == 2) }
        for file in files { pair.send(file, from: sender) }
        pair.cancel(files[1].id, on: sender)
        try await pair.connect()
        try await pair.log(sender.other).finished(files[2].id)
        try await pair.log(sender).finished(files[2].id)
        #expect(pair.log(sender).last(files[1].id)?.state == .waiting)
        #expect(pair.log(sender.other).last(files[1].id) == nil)
        try await eventually { !FileManager.default.fileExists(atPath: files[1].url.path) }
    }

    @Test(arguments: Side.allCases, Side.allCases)
    func cancelWhileDisconnected(from sender: Side, on canceller: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        pair.log(sender).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in pair.client.close() }
        pair.send(file, from: sender)
        try await pair.disconnected()
        for side in Side.allCases { try await pair.log(side).wait(file.id) { $0 == .waiting } }
        pair.cancel(file.id, on: canceller)
        try await pair.connect()
        try await pair.log(canceller.other).wait(file.id) { $0 == .failed(.cancelled) }
        try await eventually { pair.partialSizes(of: sender.other).isEmpty }
        #expect(pair.log(canceller).last(file.id)?.state == .waiting)
    }

    /// Pressed at the last moment, when the file is just being put in its place.
    @Test(arguments: Side.allCases)
    func cancelWhileStoring(from sender: Side) async throws {
        let isStoring = DispatchSemaphore(value: 0), mayStore = DispatchSemaphore(value: 0)
        let pair = try await FilePair { side, handling in
            var handling = handling
            let store = handling.store
            handling.store = { temporary, offer in
                if offer.name == "slow.bin" {
                    isStoring.signal()
                    mayStore.wait()
                }
                return try store(temporary, offer)
            }
            return handling
        }
        try await pair.connect()
        let file = try pair.sandbox.file("slow.bin", size: 1000)
        pair.send(file, from: sender)
        await withCheckedContinuation { done in DispatchQueue.global().async { isStoring.wait(); done.resume() } }
        pair.cancel(file.id, on: sender.other)
        try await pair.log(sender).wait(file.id) { $0 == .failed(.cancelled) }
        mayStore.signal()
        let next = try pair.sandbox.file("next.bin", size: 1000)
        pair.send(next, from: sender)
        try await pair.log(sender.other).finished(next.id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: pair.received(by: sender.other).path) == ["next.bin"])
        #expect(pair.log(sender.other).last(file.id)?.state == .moving)
    }

    // MARK: Pausing

    @Test(arguments: Side.allCases, Side.allCases)
    func pausedSideStartsNothingNew(from sender: Side, paused: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        pair.setPaused(true, on: paused)
        try await settle()
        let file = try pair.sandbox.file("a.bin", size: 1000)
        pair.send(file, from: sender)
        try await settle()
        #expect(pair.log(sender).last(file.id)?.state == .waiting)
        #expect(pair.log(sender.other).last(file.id) == nil)
        pair.setPaused(false, on: paused)
        try await pair.log(sender.other).finished(file.id)
        try await pair.log(sender).finished(file.id)
    }

    /// Paused and cut off in the middle of a file: that one is still finished after the reconnect, the next one waits.
    @Test(arguments: Side.allCases, Side.allCases)
    func pausedSideFinishesWhatHasBegun(from sender: Side, paused: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize), next = try pair.sandbox.file("next.bin", size: 1000)
        pair.log(sender).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in
            pair.setPaused(true, on: paused)
            pair.client.close()
        }
        pair.send(file, from: sender)
        pair.send(next, from: sender)
        try await pair.disconnected()
        try await pair.connect()
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: file.url.path))
        try await settle()
        #expect(pair.log(sender).last(next.id)?.state == .waiting)
        pair.setPaused(false, on: paused)
        try await pair.log(sender.other).finished(next.id)
    }

    // MARK: Failing

    @Test(arguments: Side.allCases)
    func oldPeerTakesNoFiles(from sender: Side) async throws {
        let pair = try await FilePair { side, handling in side == sender ? handling : nil }
        let early = try pair.sandbox.file("early.bin", size: 1000), late = try pair.sandbox.file("late.zip", size: 1000, deleteWhenDone: true)
        pair.send(early, from: sender)
        try await pair.connect()
        try await pair.log(sender).wait(early.id) { $0 == .failed(.unsupported) }
        pair.send(late, from: sender)
        try await pair.log(sender).wait(late.id) { $0 == .failed(.unsupported) }
        try await eventually { !FileManager.default.fileExists(atPath: late.url.path) }
        #expect(!pair.phoneEvents.all.contains { if case .file = $0 { true } else { false } })
        // Clips still work.
        let clip = Clip.text("still here", origin: "x")
        pair.send(clip, from: .mac)
        _ = try await pair.phoneEvents.wait { if case .clip(clip) = $0 { true } else { nil } }
    }

    @Test func featureIsAnnouncedOnlyWithHandling() async throws {
        for hasFiles in [true, false] {
            let pair = try await FilePair { _, handling in hasFiles ? handling : nil }
            try await pair.connect()
            pair.setPaused(true, on: .mac)
            let hellos = Mutex<[Hello]>([])
            _ = try await pair.phoneEvents.wait {
                if case .hello(let hello) = $0 { hellos.withLock { $0.append(hello) } }
                return hellos.withLock { $0.last?.paused == true } ? true : nil
            }
            #expect(hellos.withLock { $0 }.allSatisfy { $0.supports(Feature.files) == hasFiles })
        }
    }

    @Test(arguments: Side.allCases)
    func sourceEditedWhileSending(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize), next = try pair.sandbox.file("next.bin", size: 1000)
        pair.log(sender).whenMoved(file.id, past: 5 * megabyte) {
            let handle = try! FileHandle(forWritingTo: file.url)
            try! handle.write(contentsOf: Data("changed".utf8))
            try! handle.close()
        }
        pair.send(file, from: sender)
        pair.send(next, from: sender)
        try await pair.log(sender).wait(file.id) { $0 == .failed(.changed) }
        try await pair.log(sender.other).wait(file.id) { $0 == .failed(.failed) }
        try await pair.log(sender.other).finished(next.id)
        #expect(pair.partialSizes(of: sender.other).isEmpty)
    }

    @Test func sourceCutShortWhileSending() async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        pair.log(.mac).whenMoved(file.id, past: 5 * megabyte) { try! FileHandle(forWritingTo: file.url).truncate(atOffset: 100) }
        pair.send(file, from: .mac)
        try await pair.log(.mac).wait(file.id) { $0 == .failed(.changed) }
        try await pair.log(.phone).wait(file.id) { $0 == .failed(.failed) }
    }

    @Test func sourceEditedWhileDisconnected() async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        pair.log(.mac).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in pair.client.close() }
        pair.send(file, from: .mac)
        try await pair.disconnected()
        let handle = try FileHandle(forWritingTo: file.url)
        try handle.write(contentsOf: Sandbox.random(100))
        try handle.close()
        try await pair.connect()
        try await pair.log(.mac).wait(file.id) { $0 == .failed(.changed) }
        try await pair.log(.phone).wait(file.id) { $0 == .failed(.failed) }
    }

    @Test(arguments: Side.allCases)
    func sourceDeletedWhileSending(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: bigSize)
        let copy = pair.sandbox.root.appending(path: "copy")
        try FileManager.default.copyItem(at: file.url, to: copy)
        pair.log(sender).whenMoved(file.id, past: 5 * megabyte) { try! FileManager.default.removeItem(at: file.url) }
        pair.send(file, from: sender)
        // It was open, so all of it can still be read.
        let place = try #require(try await pair.log(sender.other).finished(file.id))
        #expect(FileManager.default.contentsEqual(atPath: place.path, andPath: copy.path))
    }

    @Test func unreadableSourcesFailAtOnce() async throws {
        let pair = try await FilePair()
        let sources = [pair.sandbox.root, pair.sandbox.root.appending(path: "missing"), pair.sandbox.root.appending(path: "pipe")]
        #expect(mkfifo(sources[2].path, 0o600) == 0)
        for url in sources {
            let file = OutgoingFile(name: "x", mime: "x/y", url: url)
            pair.send(file, from: .mac)
            try await pair.log(.mac).wait(file.id) { $0 == .failed(.unreadable) }
        }
    }

    /// Waiting files keep their descriptors, but a process may have only so many.
    @Test func manyWaitingFilesDoNotUseUpDescriptors() async throws {
        let pair = try await FilePair { _, handling in
            var handling = handling
            handling.limits.freeSpace = { _, _ in nil } // finding out takes macOS a while, and here it adds up
            return handling
        }
        func descriptors() -> Int { (0..<2048).count { fcntl($0, F_GETFD) >= 0 } }
        let before = descriptors()
        let files = try (0..<150).map { try pair.sandbox.file("\($0).bin", size: 10 + $0) }
        for file in files { pair.send(file, from: .mac) }
        for file in files { try await eventually { pair.log(.mac).last(file.id)?.size != nil } }
        #expect(descriptors() - before < 100)
        // One that was deleted while it waited fails alone.
        try FileManager.default.removeItem(at: files[140].url)
        try await pair.connect()
        try await pair.log(.phone).finished(files[149].id)
        try await pair.log(.mac).wait(files[140].id) { $0 == .failed(.unreadable) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: pair.received(by: .phone).path).count == 149)
        // Those that are through are closed at once.
        #expect(descriptors() - before < 50)
    }

    @Test(arguments: Side.allCases)
    func noSpace(from sender: Side) async throws {
        let pair = try await FilePair { _, handling in
            var handling = handling
            handling.limits.freeSpace = { _, _ in 60_000_000 }
            return handling
        }
        try await pair.connect()
        // 50 MB of the 60 have to stay free.
        let big = try pair.sandbox.file("big.bin", size: 11_000_000), small = try pair.sandbox.file("small.bin", size: 9_000_000)
        pair.send(big, from: sender)
        pair.send(small, from: sender)
        for side in Side.allCases { try await pair.log(side).wait(big.id) { $0 == .failed(.noSpace) } }
        try await pair.log(sender.other).finished(small.id)
        #expect(pair.partialSizes(of: sender.other).isEmpty)
    }

    @Test(arguments: Side.allCases, [CocoaError(.fileWriteOutOfSpace), CocoaError(.fileWriteNoPermission)])
    func storeFails(from sender: Side, error: CocoaError) async throws {
        let pair = try await FilePair { _, handling in
            var handling = handling
            handling.store = { _, _ in throw error }
            return handling
        }
        try await pair.connect()
        let file = try pair.sandbox.file("a.zip", size: 1000, deleteWhenDone: true)
        pair.send(file, from: sender)
        for side in Side.allCases { try await pair.log(side).wait(file.id) { $0 == .failed(error.code == .fileWriteOutOfSpace ? .noSpace : .failed) } }
        try await eventually { pair.partialSizes(of: sender.other).isEmpty && !FileManager.default.fileExists(atPath: file.url.path) }
    }

    @Test func namesAreMadeSafe() async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let source = try pair.sandbox.file("x", size: 10)
        let file = OutgoingFile(name: "../../.ssh/config\n", mime: "text/plain", url: source.url)
        pair.send(file, from: .phone)
        let place = try #require(try await pair.log(.mac).finished(file.id))
        #expect(place.deletingLastPathComponent().path == pair.received(by: .mac).path)
        #expect(place.lastPathComponent == "sshconfig")
        #expect(pair.log(.mac).last(file.id)?.name == "sshconfig")
    }

    @Test(arguments: Side.allCases)
    func removedDevice(from sender: Side) async throws {
        let pair = try await FilePair()
        try await pair.connect()
        let file = try pair.sandbox.file("big.zip", size: bigSize, deleteWhenDone: true), next = try pair.sandbox.file("next.bin", size: 1000)
        pair.log(.mac).whenMoved(file.id, past: 5 * megabyte) { [unowned pair] in pair.server.setTrusted([]) }
        pair.send(file, from: sender)
        pair.send(next, from: sender)
        _ = try await pair.phoneEvents.wait(timeout: 10) { if case .closed = $0 { true } else { nil } }
        try await pair.log(.phone).wait(file.id) { $0 == .waiting }
        if sender == .phone {
            try await eventually { pair.partialSizes(of: .mac).isEmpty }
        } else {
            try await eventually { !FileManager.default.fileExists(atPath: file.url.path) }
        }
        // The Mac forgot about it, so nothing more is said about its files.
        let count = pair.log(.mac).events.all.count
        try await settle()
        #expect(pair.log(.mac).events.all.count == count)
        // A file for a device that is gone doesn't wait forever.
        let late = try pair.sandbox.file("late.zip", size: 1000, deleteWhenDone: true)
        pair.send(late, from: .mac)
        try await pair.log(.mac).wait(late.id) { $0 == .failed(.failed) }
        #expect(!FileManager.default.fileExists(atPath: late.url.path))
    }

    @Test func progressIsThrottled() async throws {
        let pair = try await FilePair { _, handling in
            var handling = handling
            handling.limits.progressInterval = 3600
            return handling
        }
        try await pair.connect()
        let file = try pair.sandbox.file("big.bin", size: 5 * megabyte)
        pair.send(file, from: .mac)
        try await pair.log(.phone).finished(file.id)
        try await pair.log(.mac).finished(file.id)
        // The start, the last bytes and the end.
        let received = pair.log(.phone).events.all
        #expect(received.map(\.bytes) == [0, 5 * megabyte, 5 * megabyte])
        #expect(received.first?.state == .moving)
        let sent = pair.log(.mac).events.all
        #expect(sent.map(\.bytes) == [0, 0, 0, 5 * megabyte, 5 * megabyte])
        #expect(sent.first?.state == .waiting)
    }
}
