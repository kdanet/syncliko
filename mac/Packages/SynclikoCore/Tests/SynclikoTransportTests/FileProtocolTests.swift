import Foundation
import Network
import Synchronization
import Testing
import SynclikoProtocol
@testable import SynclikoTransport

/// A phone that says exactly what the test tells it to, and reads the Mac's file messages one after another.
private final class ScriptedPhone: @unchecked Sendable {
    let sandbox: Sandbox
    let log = FileLog()
    let clips = Recorder<Clip>()
    let server: SyncServer
    private let events = Recorder<SyncServer.Event>()
    private let client: SyncClient
    private let messages = Recorder<Message>()
    private var next = 0
    private var port: UInt16 = 0

    var received: URL { sandbox.root.appending(path: "received") }
    private var partials: URL { sandbox.root.appending(path: "partials") }
    var partialCount: Int { (try? FileManager.default.contentsOfDirectory(atPath: partials.path).count) ?? 0 }
    var receivedNames: [String] { (try? FileManager.default.contentsOfDirectory(atPath: received.path).sorted()) ?? [] }

    init(limits: FileLimits = FileLimits(), beforeStoring: @escaping @Sendable () throws -> Void = {}) async throws {
        sandbox = try Sandbox()
        let received = sandbox.root.appending(path: "received")
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        var handling = FileHandling(folder: sandbox.root.appending(path: "partials")) { temporary, offer in
            try beforeStoring()
            let place = received.appending(path: offer.name)
            try FileManager.default.moveItem(at: temporary, to: place)
            return place
        }
        handling.limits = limits
        handling.limits.progressInterval = 0
        var hello = FilePair.phoneHello
        hello.features = [Feature.files]
        client = SyncClient(identity: FilePair.phoneIdentity, hello: hello)
        server = SyncServer(configuration: .init(identity: FilePair.macIdentity, hello: FilePair.macHello, preferredPort: 0, files: handling)) { [events, log] event in
            events.record(event)
            if case .file(let transfer, _) = event { log.record(transfer) }
        }
        server.start(trustedFingerprints: [FilePair.phoneIdentity.fingerprint])
        port = try await events.wait { if case .listening(let port) = $0 { port } else { nil } }
        try await connect()
    }

    deinit {
        client.close()
        server.stop()
    }

    func connect() async throws {
        let before = count { if case .peerConnected = $0 { true } else { false } }
        try client.connect(host: "127.0.0.1", port: port, serverFingerprint: FilePair.macIdentity.fingerprint) { [messages, clips] event in
            if case .file(let message) = event { messages.record(message) }
            if case .clip(let clip) = event { clips.record(clip) }
        }
        try await eventually { self.count { if case .peerConnected = $0 { true } else { false } } > before }
    }

    func disconnect() async throws {
        let before = disconnections
        client.close()
        try await disconnected(times: before + 1)
    }

    func disconnected(times: Int, timeout: TimeInterval = 5) async throws { try await eventually(timeout: timeout) { self.disconnections >= times } }

    var disconnections: Int { count { if case .peerDisconnected = $0 { true } else { false } } }

    private func count(_ match: (SyncServer.Event) -> Bool) -> Int { events.all.count(where: match) }

    func say(_ message: Message) { client.session!.send(message) }

    /// Reads nothing more from the connection, like a phone on a bad network, until the semaphore is signalled.
    func stopListening() -> DispatchSemaphore {
        let listen = DispatchSemaphore(value: 0)
        client.queue.async { listen.wait() }
        return listen
    }

    /// Takes a moment for every piece it reads, like a phone on a slow network.
    func listenSlowly() {
        client.queue.async { [weak self] in
            usleep(10_000)
            self?.listenSlowly()
        }
    }

    /// The next file message from the Mac.
    func hear(sourceLocation: SourceLocation = #_sourceLocation) async throws -> Message {
        try await eventually(sourceLocation: sourceLocation) { self.messages.all.count > self.next }
        next += 1
        return messages.all[next - 1]
    }

    func hearNothing(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await settle()
        #expect(messages.all.dropFirst(next).map(\.type) == [], sourceLocation: sourceLocation)
    }

    func hearOffer(sourceLocation: SourceLocation = #_sourceLocation) async throws -> FileOffer {
        guard case .fileOffer(let offer) = try await hear(sourceLocation: sourceLocation) else { throw Unexpected() }
        return offer
    }

    /// The payload of the next message, which has to be the chunk at `offset`.
    func hearChunk(at offset: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Data {
        guard case .fileChunk(let chunk, let data) = try await hear(sourceLocation: sourceLocation) else { throw Unexpected() }
        #expect(chunk.offset == offset, sourceLocation: sourceLocation)
        return data
    }

    func send(_ file: OutgoingFile) { server.sendFile(file, to: FilePair.phoneIdentity.fingerprint) }

    struct Unexpected: Error {}
}

private let chunk = SynclikoProtocol.chunkSize
private let window = SynclikoProtocol.fileWindow

private func accept(_ id: String, _ offset: Int) -> Message { .fileAccept(FilePosition(id: id, offset: offset)) }
private func progress(_ id: String, _ offset: Int) -> Message { .fileProgress(FilePosition(id: id, offset: offset)) }
private func piece(_ id: String, _ offset: Int, _ data: Data) -> Message { .fileChunk(FilePosition(id: id, offset: offset), data) }
private func offer(_ id: String, name: String = "a.bin", size: Int?) -> Message { .fileOffer(FileOffer(id: id, name: name, mime: "x/y", size: size)) }
private func end(_ id: String, _ data: Data) -> Message { .fileEnd(FileEnd(id: id, size: data.count, sha256: data.sha256Hex)) }
private func done(_ id: String) -> Message { .fileDone(FileDone(id: id)) }
private func cancel(_ id: String, _ reason: FileCancel.Reason) -> Message { .fileCancel(FileCancel(id: id, reason: reason)) }

/// The finer points of PROTOCOL.md §7, with a scripted phone on the other end.
@Suite(.serialized) struct FileSendingTests {
    @Test func staysWithinTheWindow() async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 10 * window)
        phone.send(file)
        #expect(try await phone.hearOffer() == FileOffer(id: file.id, name: "a.bin", mime: file.mime, size: 10 * window))
        phone.say(accept(file.id, 0))
        for offset in stride(from: 0, to: window, by: chunk) { #expect(try await phone.hearChunk(at: offset).count == chunk) }
        try await phone.hearNothing()
        // A clip doesn't care that the file is stuck.
        let clip = Clip.text("quick", origin: "mac-1")
        phone.server.broadcast(clip)
        _ = try await phone.clips.wait { $0 == clip ? true : nil }
        phone.say(progress(file.id, chunk))
        _ = try await phone.hearChunk(at: window)
        try await phone.hearNothing()
        #expect(phone.log.last(file.id)?.bytes == chunk)
    }

    /// A picture copied while a lot of file data is queued overtakes what hasn't left yet, although it's sent in pieces too.
    @Test func fileDataWaitsForClips() async throws {
        let queue = DispatchQueue(label: "test.sender"), pin = FilePair.phoneIdentity.fingerprint
        let listener = try NWListener(using: TLS.parameters(TLS.options(identity: FilePair.macIdentity, queue: queue) { $0 == pin }))
        defer { listener.cancel() }
        let sender = Mutex<SyncSession?>(nil)
        listener.newConnectionHandler = { connection in
            let session = SyncSession(connection: connection, queue: queue)
            sender.withLock { $0 = session }
            session.start { session, event in if case .secured = event { session.send(.hello(FilePair.macHello)) } }
        }
        listener.start(queue: queue)
        try await eventually { (listener.port?.rawValue ?? 0) != 0 }

        let events = Recorder<SyncSession.Event>()
        let client = SyncClient(identity: FilePair.phoneIdentity, hello: FilePair.phoneHello)
        try client.connect(host: "127.0.0.1", port: listener.port!.rawValue, serverFingerprint: FilePair.macIdentity.fingerprint) { events.record($0) }
        defer { client.close() }
        _ = try await events.wait { if case .hello = $0 { true } else { nil } }

        let session = try #require(sender.withLock { $0 })
        let picture = Clip.make(kind: .image, mime: "image/png", content: Data(count: 3 * chunk), origin: "mac-1")
        queue.sync {
            session.send(picture) // looked at only after this block
            for index in 0..<8 { session.sendFileData(piece("1", index * chunk, Data(count: chunk))) }
        }
        _ = try await events.wait { if case .file(.fileChunk(let last, _)) = $0, last.offset == 7 * chunk { true } else { nil } }
        let order: [Int] = events.all.compactMap {
            switch $0 {
            case .file(.fileChunk(let position, _)): position.offset / chunk
            case .clip: -1
            default: nil
            }
        }
        #expect(order.filter { $0 >= 0 } == Array(0..<8))
        #expect(try #require(order.firstIndex(of: -1)) <= 4, "\(order)")
    }

    /// The phone has more than it could tell before the connection broke, or less than it had told, or stopped in the middle of a chunk.
    @Test(arguments: [0, 1000, chunk, 4 * chunk, 6 * chunk, 12 * chunk, 13 * chunk + 5, 20 * chunk + 77] as [Int])
    func goesOnFromWhereThePhoneSays(offset: Int) async throws {
        let phone = try await ScriptedPhone()
        let size = 20 * chunk + 77
        let file = try phone.sandbox.file("a.bin", size: size)
        let content = try Data(contentsOf: file.url)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.say(accept(file.id, 0))
        for index in 0..<8 { _ = try await phone.hearChunk(at: index * chunk) }
        phone.say(progress(file.id, 4 * chunk))
        for index in 8..<12 { _ = try await phone.hearChunk(at: index * chunk) }
        try await phone.disconnect()
        #expect(phone.log.last(file.id)?.state == .waiting)

        try await phone.connect()
        #expect(try await phone.hearOffer().id == file.id)
        phone.say(accept(file.id, offset))
        var got = content.prefix(offset)
        while got.count < size {
            got += try await phone.hearChunk(at: got.count)
            phone.say(progress(file.id, got.count))
        }
        #expect(got == content)
        #expect(try await phone.hear() == end(file.id, content))
        phone.say(done(file.id))
        try await phone.log.finished(file.id)
        #expect(phone.log.events.all.first { $0.state == .moving && $0.bytes == offset } != nil)
    }

    /// What was sent on the last connection isn't read from the disk again, which would take a while for a big file.
    @Test func resumesWithoutReadingAgain() async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 10 * chunk)
        let content = try Data(contentsOf: file.url)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.say(accept(file.id, 0))
        for index in 0..<8 { _ = try await phone.hearChunk(at: index * chunk) }
        try await phone.disconnect()
        // Different at the start, but with the same time: only reading it again would show.
        var status = stat()
        #expect(stat(file.url.path, &status) == 0)
        let handle = try FileHandle(forWritingTo: file.url)
        try handle.write(contentsOf: Data(count: chunk))
        try handle.close()
        #expect(utimensat(AT_FDCWD, file.url.path, [status.st_atimespec, status.st_mtimespec], 0) == 0)

        try await phone.connect()
        _ = try await phone.hearOffer()
        phone.say(accept(file.id, 5 * chunk))
        for index in 5..<10 { _ = try await phone.hearChunk(at: index * chunk) }
        #expect(try await phone.hear() == end(file.id, content))
    }

    @Test(arguments: [-1, 1001])
    func impossibleOffset(offset: Int) async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 1000)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.say(accept(file.id, offset))
        #expect(try await phone.hear() == cancel(file.id, .failed))
        try await phone.log.wait(file.id) { $0 == .failed(.failed) }
    }

    @Test func cancelledFileIsNotSentAnyFurther() async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 2 * window)
        phone.send(file)
        _ = try await phone.hearOffer()
        // The connection is busy with a big clip, so the file's first chunks have to wait.
        let clip = Clip.make(kind: .image, mime: "image/png", content: Data(count: SynclikoProtocol.maxClipSize), origin: "mac-1")
        phone.server.broadcast(clip)
        phone.say(accept(file.id, 0))
        let listen = phone.stopListening()
        try await settle()
        #expect(phone.log.last(file.id)?.state == .moving)
        phone.server.cancelFile(file.id, with: FilePair.phoneIdentity.fingerprint)
        listen.signal()
        #expect(try await phone.hear() == cancel(file.id, .cancelled))
        _ = try await phone.clips.wait { $0.id == clip.id ? true : nil }
        try await phone.hearNothing()
    }

    @Test func ignoresWhatIsNotAboutTheCurrentFile() async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 3 * window)
        phone.send(file)
        _ = try await phone.hearOffer()
        for message in [accept("other", 5), done("other"), cancel("other", .failed), progress(file.id, 5)] { phone.say(message) }
        try await phone.hearNothing()
        phone.say(accept(file.id, 0))
        for offset in stride(from: 0, to: window, by: chunk) { _ = try await phone.hearChunk(at: offset) }
        // Too late, about another file, or more than was ever sent.
        for message in [accept(file.id, chunk), progress("other", chunk), done("other"), cancel("other", .cancelled), progress(file.id, window + 1)] { phone.say(message) }
        try await phone.hearNothing()
        #expect(phone.log.last(file.id)?.state == .moving)
        #expect(phone.log.last(file.id)?.bytes == 0)
    }

    @Test func fileThePhoneHasAlready() async throws {
        let phone = try await ScriptedPhone()
        let file = try phone.sandbox.file("a.bin", size: 1000)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.say(done(file.id))
        try await phone.log.finished(file.id)
        #expect(phone.log.last(file.id)?.bytes == 1000)
    }

    @Test func givesUpOnAPhoneThatNeverAnswers() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(silence: 0.2))
        let file = try phone.sandbox.file("a.bin", size: 1000)
        phone.send(file)
        for attempt in 1...3 {
            #expect(try await phone.hearOffer().id == file.id)
            #expect(phone.log.last(file.id)?.state == .waiting)
            try await phone.disconnected(times: attempt)
            if attempt < 3 { try await phone.connect() }
        }
        try await phone.log.wait(file.id) { $0 == .failed(.failed) }
        // The phone may be holding a part of it, so it's told.
        try await phone.connect()
        #expect(try await phone.hear() == cancel(file.id, .failed))
        try await phone.hearNothing()
    }

    /// A bad connection isn't a reason to give up as long as every new one gets the file a little further.
    @Test func keepsTryingWhileItGetsSomewhere() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(silence: 0.5))
        let file = try phone.sandbox.file("a.bin", size: 10 * window)
        phone.send(file)
        for attempt in 0..<4 {
            _ = try await phone.hearOffer()
            phone.say(accept(file.id, attempt * chunk))
            for index in 0..<8 { _ = try await phone.hearChunk(at: (attempt + index) * chunk) }
            phone.say(progress(file.id, (attempt + 1) * chunk))
            _ = try await phone.hearChunk(at: (attempt + 8) * chunk)
            try await phone.disconnected(times: attempt + 1)
            #expect(phone.log.last(file.id)?.state == .waiting)
            try await phone.connect()
        }
        #expect(try await phone.hearOffer().id == file.id)
    }

    /// Big pictures go before the file, and the phone has nothing to say until all of one is there.
    @Test func slowClipBeforeAFileIsNotSilence() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(silence: 1))
        let file = try phone.sandbox.file("a.bin", size: 1000)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.listenSlowly()
        phone.say(accept(file.id, 0))
        let clip = Clip.make(kind: .image, mime: "image/png", content: Data(count: SynclikoProtocol.maxClipSize), origin: "mac-1")
        // Each one replaces the last before that is through.
        for _ in 0..<10 {
            phone.server.broadcast(clip)
            try await Task.sleep(for: .milliseconds(300))
        }
        #expect(phone.disconnections == 0)
        #expect(phone.log.last(file.id)?.state == .moving)
        // But a phone that doesn't take any more of it is gone.
        let listen = phone.stopListening()
        defer { listen.signal() }
        try await phone.disconnected(times: 1)
    }

    /// Checking a big file and moving it may take longer than anything else.
    @Test func waitsLongerForTheLastAnswer() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(silence: 0.4, commit: 1.5))
        let file = try phone.sandbox.file("a.bin", size: 1000)
        phone.send(file)
        _ = try await phone.hearOffer()
        phone.say(accept(file.id, 0))
        _ = try await phone.hearChunk(at: 0)
        phone.say(progress(file.id, 1000))
        _ = try await phone.hear()
        try await Task.sleep(for: .milliseconds(1000))
        #expect(phone.disconnections == 0)
        try await phone.disconnected(times: 1)
    }

    /// It holds the offer until its user resumes syncing, which may take hours. After that it has to answer.
    @Test func waitsForAPausedPhone() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(silence: 0.2))
        var hello = FilePair.phoneHello
        hello.features = [Feature.files]
        hello.paused = true
        phone.say(.hello(hello))
        try await settle()
        phone.send(try phone.sandbox.file("a.bin", size: 1000))
        _ = try await phone.hearOffer()
        try await Task.sleep(for: .milliseconds(600))
        #expect(phone.disconnections == 0)
        hello.paused = false
        phone.say(.hello(hello))
        try await phone.disconnected(times: 1)
    }
}

@Suite(.serialized) struct FileReceivingTests {
    @Test(arguments: [0, 100, chunk + 5])
    func unknownSize(size: Int) async throws {
        let phone = try await ScriptedPhone()
        let content = Sandbox.random(size)
        phone.say(offer("1", size: nil))
        #expect(try await phone.hear() == accept("1", 0))
        for offset in stride(from: 0, to: size, by: chunk) {
            let data = Data(content[offset..<min(offset + chunk, size)])
            phone.say(piece("1", offset, data))
            #expect(try await phone.hear() == progress("1", offset + data.count))
        }
        #expect(phone.log.last("1")?.size == nil)
        phone.say(end("1", content))
        #expect(try await phone.hear() == done("1"))
        let place = try #require(try await phone.log.finished("1"))
        #expect(try Data(contentsOf: place) == content)
        #expect(phone.log.last("1")?.size == size)
    }

    @Test func badTransfersAreDropped() async throws {
        let phone = try await ScriptedPhone()
        let data = Sandbox.random(1000), other = Sandbox.random(1000)
        let bad: [(Int?, [Message])] = [
            (-1, []),
            (1000, [piece("x", 1, data)]),
            (999, [piece("x", 0, data)]),
            (nil, [piece("x", 0, Data(count: chunk + 1))]),
            (1000, [end("x", data)]),
            (2000, [piece("x", 0, data), end("x", data)]),
            (1000, [piece("x", 0, data), end("x", other)]),
        ]
        for (index, (size, messages)) in bad.enumerated() {
            phone.say(offer("\(index)", size: size))
            if (size ?? 0) >= 0 { #expect(try await phone.hear() == accept("\(index)", 0)) }
            for message in messages {
                switch message {
                case .fileChunk(let position, let data): phone.say(piece("\(index)", position.offset, data))
                case .fileEnd(let end): phone.say(.fileEnd(FileEnd(id: "\(index)", size: end.size, sha256: end.sha256)))
                default: break
                }
            }
            var answer = try await phone.hear()
            if case .fileProgress = answer { answer = try await phone.hear() }
            #expect(answer == cancel("\(index)", .failed), "\(index)")
            // Whatever else was on its way is ignored.
            phone.say(piece("\(index)", 0, data))
            phone.say(end("\(index)", data))
        }
        try await phone.hearNothing()
        #expect(phone.receivedNames == [])
        #expect(phone.partialCount == 0)
        #expect(phone.log.events.all.count { $0.state == .failed(.failed) } == bad.count - 1)
    }

    /// The phone didn't hear that the file arrived, and offers it again.
    @Test func finishedFileIsNotTakenTwice() async throws {
        let phone = try await ScriptedPhone()
        let data = Sandbox.random(1000)
        phone.say(offer("1", size: 1000))
        _ = try await phone.hear()
        phone.say(piece("1", 0, data))
        phone.say(end("1", data))
        try await phone.log.finished("1")
        #expect(try await phone.hear() == progress("1", 1000))
        #expect(try await phone.hear() == done("1"))
        try await phone.disconnect()
        try await phone.connect()
        phone.server.setPaused(true)
        phone.say(offer("1", size: 1000))
        #expect(try await phone.hear() == done("1"))
        #expect(phone.receivedNames == ["a.bin"])
    }

    /// The connection breaks while the file is being put in its place.
    @Test func doneIsToldOnTheNextConnection() async throws {
        let mayStore = DispatchSemaphore(value: 0)
        let phone = try await ScriptedPhone(beforeStoring: { mayStore.wait() })
        let data = Sandbox.random(1000)
        phone.say(offer("1", size: 1000))
        _ = try await phone.hear()
        phone.say(piece("1", 0, data))
        #expect(try await phone.hear() == progress("1", 1000))
        phone.say(end("1", data))
        try await settle()
        try await phone.disconnect()
        try await phone.connect()
        phone.say(offer("1", size: 1000))
        // Neither accepted anew nor refused while that isn't known yet.
        try await phone.hearNothing()
        mayStore.signal()
        #expect(try await phone.hear() == done("1"))
        #expect(try await phone.hear() == done("1"))
        #expect(phone.receivedNames == ["a.bin"])
        #expect(phone.partialCount == 0)
    }

    /// The same, but the file can't be put there: one answer is enough for that and for the new offer.
    @Test func failureIsToldOnTheNextConnection() async throws {
        let mayStore = DispatchSemaphore(value: 0)
        let phone = try await ScriptedPhone(limits: FileLimits(freeSpace: { _, _ in nil }), beforeStoring: {
            mayStore.wait()
            throw CocoaError(.fileWriteNoPermission)
        })
        let data = Sandbox.random(1000)
        phone.say(offer("1", size: 1000))
        _ = try await phone.hear()
        phone.say(piece("1", 0, data))
        #expect(try await phone.hear() == progress("1", 1000))
        phone.say(end("1", data))
        try await settle()
        try await phone.disconnect()
        try await phone.connect()
        phone.say(offer("1", size: 1000))
        try await phone.hearNothing()
        mayStore.signal()
        #expect(try await phone.hear() == cancel("1", .failed))
        try await phone.hearNothing()
        #expect(phone.log.last("1")?.state == .failed(.failed))
        #expect(phone.partialCount == 0)
    }

    @Test func absurdSizeIsRefused() async throws {
        let phone = try await ScriptedPhone()
        phone.say(offer("1", size: .max))
        #expect(try await phone.hear() == cancel("1", .noSpace))
        #expect(phone.partialCount == 0)
    }

    /// Whatever isn't written yet is held in memory, so there's a limit to how much the phone may send ahead.
    @Test func windowIsEnforced() async throws {
        let offers = Atomic(0), mayWrite = DispatchSemaphore(value: 0)
        let phone = try await ScriptedPhone(limits: FileLimits(freeSpace: { _, _ in
            if offers.add(1, ordering: .relaxed).newValue == 2 { mayWrite.wait() }
            return nil
        }))
        phone.say(offer("1", size: nil))
        _ = try await phone.hear()
        phone.say(piece("1", 0, Data(count: 1000)))
        #expect(try await phone.hear() == progress("1", 1000))
        // Only to hold up the writing.
        phone.say(offer("1", size: nil))
        try await eventually { offers.load(ordering: .relaxed) == 2 }
        for index in 0..<8 { phone.say(piece("1", 1000 + index * chunk, Data(count: chunk))) }
        try await phone.hearNothing()
        phone.say(piece("1", 1000 + window, Data(count: 1)))
        #expect(try await phone.hear() == cancel("1", .failed))
        mayWrite.signal()
        try await phone.hearNothing()
        #expect(phone.partialCount == 0)
    }

    @Test func goesOnWithWhatWasWritten() async throws {
        let phone = try await ScriptedPhone()
        let data = Sandbox.random(3 * chunk)
        phone.say(offer("1", size: data.count))
        _ = try await phone.hear()
        phone.say(piece("1", 0, data.prefix(chunk)))
        #expect(try await phone.hear() == progress("1", chunk))
        try await phone.disconnect()
        try await phone.connect()
        // Not before it is offered on this connection.
        phone.say(piece("1", chunk, Data(data[chunk..<2 * chunk])))
        try await phone.hearNothing()
        phone.server.setPaused(true) // what has begun is finished all the same
        phone.say(offer("1", size: data.count))
        #expect(try await phone.hear() == accept("1", chunk))
        phone.say(piece("1", chunk, Data(data[chunk..<2 * chunk])))
        phone.say(piece("1", 2 * chunk, Data(data[(2 * chunk)...])))
        phone.say(end("1", data))
        let place = try #require(try await phone.log.finished("1"))
        #expect(try Data(contentsOf: place) == data)
    }

    @Test func unfinishedFileIsForgottenWhenThePhoneMovesOn() async throws {
        let phone = try await ScriptedPhone(limits: FileLimits(reoffer: 0.6))
        for id in ["1", "2", "3"] {
            phone.say(offer(id, size: 1000))
            #expect(try await phone.hear() == accept(id, 0))
        }
        for id in ["1", "2"] { #expect(phone.log.last(id)?.state == .failed(.failed)) }
        try await eventually { phone.partialCount == 1 }
        // Offered again in time: kept.
        try await phone.disconnect()
        try await phone.connect()
        phone.say(offer("3", size: 1000))
        #expect(try await phone.hear() == accept("3", 0))
        try await Task.sleep(for: .milliseconds(900))
        #expect(phone.log.last("3")?.state == .moving)
        // Not offered again.
        try await phone.disconnect()
        try await phone.connect()
        try await phone.log.wait("3") { $0 == .failed(.failed) }
        try await eventually { phone.partialCount == 0 }
    }

    @Test func withdrawnOfferIsNotAccepted() async throws {
        let phone = try await ScriptedPhone()
        // Withdrawn at once: whether it was accepted by then or not, nothing stays behind.
        phone.say(offer("1", size: 1000))
        phone.say(cancel("1", .cancelled))
        try await settle()
        #expect(phone.partialCount == 0)
        #expect(phone.log.last("1")?.state != .moving)
        // Withdrawn, or cut off, while syncing is paused here.
        phone.server.setPaused(true)
        try await settle()
        phone.say(offer("2", size: 1000))
        phone.say(cancel("2", .cancelled))
        phone.say(offer("3", size: 1000))
        try await phone.hearNothing()
        try await phone.disconnect()
        try await phone.connect()
        phone.server.setPaused(false)
        try await phone.hearNothing()
        #expect(phone.log.events.all.allSatisfy { $0.id == "1" })
    }

    @Test func cancelledFileIsRefusedLater() async throws {
        let phone = try await ScriptedPhone()
        phone.say(offer("1", size: 1000))
        _ = try await phone.hear()
        phone.server.cancelFile("1", with: FilePair.phoneIdentity.fingerprint)
        #expect(try await phone.hear() == cancel("1", .cancelled))
        phone.say(offer("1", size: 1000))
        #expect(try await phone.hear() == cancel("1", .cancelled))
        #expect(phone.partialCount == 0)
    }
}
