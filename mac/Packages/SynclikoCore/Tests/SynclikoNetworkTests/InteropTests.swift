import Foundation
import Network
import Testing
@testable import SynclikoNetwork

/// Against the reference in Rust, as a program of its own that is driven through its local socket.
@Suite(.serialized, .enabled(if: FileManager.default.isExecutableFile(atPath: Reference.program.path(percentEncoded: false)), "linux/target/debug/syncliko isn't built"))
struct InteropTests {
    /// Text and a 5 MB image both ways, and a file both ways.
    private func exchange(_ mine: TestDevice, _ other: Reference) async throws {
        try await mine.sees(1)
        try await other.sees(1)
        let events = try await other.watch()

        #expect(await mine.copy("от Mac: привет\r\nстрока") == 1)
        try await events.wait("a text") { if $0.is == "clip", $0.text == "от Mac: привет\nстрока", $0.json["apply"]?.bool == true { () } else { nil } }
        try await mine.log.wait("the receipt") { if case .delivered = $0 { () } else { nil } }
        #expect(try await other.ask(["do": "copy", "data": b64Standard("от Rust")]).json["devices"]?.int == 1)
        try await mine.gets("от Rust")

        let picture = image(5_000_000)
        await mine.node.copy(.image(picture, mime: "image/png", isSensitive: true))
        let got = try await events.wait("an image") { $0.is == "clip" && $0.json["kind"]?.string == "image" ? $0 : nil }
        #expect(got.data == picture && got.json["secret"]?.bool == true)
        let back = Data(picture.reversed())
        _ = try await other.ask(["do": "copy", "data": .string(back.base64EncodedString()), "mime": "image/jpeg", "secret": true])
        let clip = try await mine.getsImage()
        #expect(clip.content == back && clip.mime == "image/jpeg" && clip.isSensitive)

        let content = image(7_000_001)
        let file = mine.folder.appending(path: "отчёт за год.bin")
        try content.write(to: file)
        _ = try await mine.node.sendFile(file, to: other.key)
        #expect(try await mine.file() == nil)
        #expect(try Data(contentsOf: other.received.appending(path: "отчёт за год.bin")) == content)
        #expect(try await other.ask(["do": "send", "path": .string(file.path(percentEncoded: false)), "to": .string(mine.key.description)]).is == "transfer")
        let place = try #require(try await mine.file())
        #expect(try Data(contentsOf: place) == content && place.lastPathComponent == "отчёт за год.bin")
    }

    /// We show the code, the reference joins. Then it restarts, and we remove it.
    @Test func weInvite() async throws {
        let (mine, other) = try await (TestDevice("Mac"), Reference())
        let joining = try await other.open()
        try await joining.send(["do": "join", "invite": .string(mine.node.openPairing().url)])
        let theirs = try await joining.answer("compare")
        #expect(try await mine.digits() == theirs.json["digits"]?.string)
        #expect(theirs.json["name"]?.string == "Mac" && theirs.json["os"]?.string == "test" && theirs.json["devices"]?.int == 2)
        try await joining.send(["do": "answer", "yes": true])
        await mine.node.answer(true)
        try await mine.paired()
        _ = try await joining.answer("done")
        try await exchange(mine, other)

        try await other.stop()
        try await mine.sees(0)
        await mine.copy("пока его не было")
        try await other.start()
        try await mine.sees(1)
        try await other.sees(1)
        try await other.has("пока его не было")
        _ = try await other.ask(["do": "copy", "data": b64Standard("снова тут")])
        try await mine.gets("снова тут")

        let events = try await other.watch()
        try await mine.node.remove([other.key])
        try await events.wait("the news") { $0.is == "removed" && $0.json["by"]?.string == "Mac" ? () : nil }
        #expect(await mine.node.status().devices.isEmpty)
        #expect(await mine.copy("без него") == 0)
        await mine.stop()
        try await other.end()
    }

    /// The reference shows the code, we join. Then we restart, and it removes us.
    @Test func weJoin() async throws {
        let (mine, other) = try await (TestDevice("Mac"), Reference())
        let inviting = try await other.open()
        try await inviting.send(["do": "pair"])
        var invite = try #require(NetworkInvite(try await inviting.answer("invite").json["url"]?.string ?? ""))
        invite.hosts = ["127.0.0.1"]
        await mine.node.join(.invite(invite.url))
        #expect(try await inviting.answer("compare").json["digits"]?.string == mine.digits())
        await mine.node.answer(true)
        try await inviting.send(["do": "answer", "yes": true])
        _ = try await inviting.answer("done")
        try await mine.paired()
        try await exchange(mine, other)

        await mine.node.stop()
        try await other.sees(0)
        let again = try await TestDevice(restarted: mine)
        try await again.sees(1)
        try await other.sees(1)
        await again.copy("после перезапуска")
        try await other.has("после перезапуска")

        #expect(try await other.ask(["do": "remove", "keys": .array([.string(mine.key.description)])]).is == "ok")
        try await again.log.wait("the news") { if case .removed(by: "Rust") = $0 { () } else { nil } }
        #expect(await again.copy("меня нет") == 0)
        await again.stop()
        try await other.end()
    }

    /// Digits compared without an invite, and a refusal.
    @Test func weJoinByComparing() async throws {
        let (mine, other) = try await (TestDevice("Mac"), Reference())
        for yes in [false, true] {
            let inviting = try await other.open()
            try await inviting.send(["do": "pair", "nearby": true])
            _ = try await inviting.answer("invite")
            await mine.node.joinForTest(other.key, at: other.port)
            #expect(try await inviting.answer("compare").json["digits"]?.string == mine.digits())
            await mine.node.answer(true)
            try await inviting.send(["do": "answer", "yes": .bool(yes)])
            if yes { try await mine.paired() } else { #expect(try await mine.failure() == .declined) }
        }
        try await mine.sees(1)
        await mine.stop()
        try await other.end()
    }

    /// Two of ours and the reference between them: they learn of each other through it, and each forwards for the others.
    @Test func threeInOneNetwork() async throws {
        let (a, b, other) = try await (TestDevice("A"), TestDevice("B"), Reference())
        for device in [a, b] {
            let joining = try await other.open()
            try await joining.send(["do": "join", "invite": .string(device.node.openPairing().url)])
            // The second one joins the network that the reference is in by now.
            #expect(try await joining.answer("compare").json["digits"]?.string == device.digits())
            await device.node.answer(true)
            try await joining.send(["do": "answer", "yes": true])
            _ = try await joining.answer("done")
            // Only when it has the statements can it let the next one in there.
            if device === a { try await a.sees(1) }
        }
        try await a.sees(2)
        try await b.sees(2)
        try await other.sees(2)
        #expect(await a.node.status().devices.first { $0.name == "B" }?.addedBy == "Rust")
        #expect(await a.copy("всем") == 2)
        try await b.gets("всем")
        try await other.has("всем")

        // Without a connection between the two of ours it goes through the reference, and back the same way.
        await a.node.cutForTest(b.key)
        await b.node.cutForTest(a.key)
        try await a.until("cut off") { $0.devices.first { $0.name == "B" }?.link == .away }
        let picture = image(3_000_000)
        #expect(await a.node.copy(.image(picture, mime: "image/png")) == 1)
        #expect(try await b.getsImage().content == picture)

        // Ours in the middle: the reference copies, A passes it on to B. The reference calls B again at once, so it may take some tries.
        await a.node.callForTest(b.key)
        try await a.sees(2)
        var sent = 0
        for i in 0..<20 where sent != 1 {
            await b.node.cutForTest(other.key)
            sent = try await other.ask(["do": "copy", "data": b64Standard("через Mac \(i)")]).json["devices"]?.int ?? 0
            try await b.gets("через Mac \(i)")
        }
        #expect(sent == 1)
        #expect(try await other.ask(["do": "remove", "keys": .array([.string(b.key.description)])]).is == "ok")
        try await b.log.wait("the news") { if case .removed(by: "Rust") = $0 { () } else { nil } }
        try await a.until("rid of B") { $0.devices.count == 1 }
        for device in [a, b] { await device.stop() }
        try await other.end()
    }

    /// The reference as a server: nothing by itself, and only what it was given.
    @Test func theReferenceAsAServer() async throws {
        let (mine, other) = try await (TestDevice("Mac"), Reference(arguments: ["--headless"]))
        let joining = try await other.open()
        try await joining.send(["do": "join", "invite": .string(mine.node.openPairing().url)])
        _ = try await joining.answer("compare")
        #expect(try await mine.log.wait("a limited device") { if case .compare(_, _, _, _, let adds, let limited) = $0 { adds && limited } else { nil } })
        try await joining.send(["do": "answer", "yes": true])
        await mine.node.answer(true)
        _ = try await joining.answer("done")
        try await mine.sees(1)
        #expect(await mine.copy("пароль") == 0)
        let asking = try await other.open()
        try await asking.send(["do": "paste", "ask": true])
        let key = try await mine.log.wait("the question") { if case .asked(let key, name: "Rust") = $0 { key } else { nil } }
        await mine.node.give(key, true)
        #expect(try await asking.answer("clip").text == "пароль")
        _ = try await other.ask(["do": "copy", "data": b64Standard("вывод")])
        try await mine.log.wait("an offer") { if case .offered(let clip, from: "Rust") = $0, clip.text == "вывод" { () } else { nil } }
        await mine.stop()
        try await other.end()
    }

    /// And we as one: `askClip` is answered by the person there.
    @Test func weAsAServer() async throws {
        let (mine, other) = try await (TestDevice("vps", headless: true), Reference())
        let inviting = try await other.open()
        try await inviting.send(["do": "pair"])
        var invite = try #require(NetworkInvite(try await inviting.answer("invite").json["url"]?.string ?? ""))
        invite.hosts = ["127.0.0.1"]
        await mine.node.join(.invite(invite.url))
        #expect(try await inviting.answer("compare").json["limited"]?.bool == true)
        _ = try await mine.digits()
        await mine.node.answer(true)
        try await inviting.send(["do": "answer", "yes": true])
        try await mine.sees(1)
        #expect(await mine.node.status().isLimited)
        let events = try await other.watch()
        #expect(try await other.ask(["do": "copy", "data": b64Standard("тайна")]).json["devices"]?.int == 0)
        #expect(await mine.node.ask())
        try await events.wait("the question") { $0.is == "asked" ? () : nil }
        _ = try await other.ask(["do": "give", "key": .string(mine.key.description), "yes": false])
        try await mine.log.wait("a no") { if case .refused = $0 { () } else { nil } }
        #expect(await mine.node.ask())
        try await events.wait("the question") { $0.is == "asked" ? () : nil }
        _ = try await other.ask(["do": "give", "key": .string(mine.key.description), "yes": true])
        try await mine.gets("тайна")
        await mine.stop()
        try await other.end()
    }
}

func b64Standard(_ text: String) -> JSON { .string(Data(text.utf8).base64EncodedString()) }

extension NetworkNode {
    /// Breaks the connection and keeps it from coming back.
    func cutForTest(_ key: DeviceKey) {
        dials[key] = Dial(next: .max)
        if let conn = up(key) { drop(conn) }
        dials[key] = Dial(next: .max)
    }
    func callForTest(_ key: DeviceKey) { dials[key] = nil }
}

// MARK: - The reference

indirect enum JSON: Codable, Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral {
    case string(String), number(Double), bool(Bool), array([JSON]), object([String: JSON]), null

    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSON].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSON].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var string: String? { if case .string(let v) = self { v } else { nil } }
    var int: Int? { if case .number(let v) = self { Int(v) } else { nil } }
    var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
    var array: [JSON] { if case .array(let v) = self { v } else { [] } }
    subscript(_ key: String) -> JSON? { if case .object(let v) = self { v[key] } else { nil } }
}

struct Reply: Sendable {
    let json: JSON
    var `is`: String { json["is"]?.string ?? "" }
    var data: Data? { json["data"]?.string.flatMap { Data(base64Encoded: $0) } }
    var text: String? { json["kind"]?.string == "image" ? nil : data.flatMap { String(data: $0, encoding: .utf8) } }
}

/// `syncliko run` in folders of its own.
final class Reference: @unchecked Sendable {
    static let program = repository.appending(path: "linux/target/debug/syncliko")

    let home: URL
    let received: URL
    let port: UInt16
    private let arguments: [String]
    private var process: Process?
    private(set) var key: DeviceKey!

    init(arguments: [String] = []) async throws {
        // Short: the path of a Unix socket has at most 104 characters.
        var template = Array("/tmp/slk.XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw Missing(description: "no folder") }
        home = URL(filePath: String(cString: made), directoryHint: .isDirectory)
        received = home.appending(path: "received")
        port = try Self.freePort()
        self.arguments = arguments
        try await start()
        key = try #require(DeviceKey(try await ask(["do": "status"]).json["key"]?.string ?? ""))
    }

    /// After a failed test.
    deinit {
        process?.terminate()
        try? FileManager.default.removeItem(at: home)
    }

    func start() async throws {
        let process = Process()
        process.executableURL = Self.program
        process.arguments = ["run", "--no-discovery", "--port", String(port), "--name", "Rust"] + arguments
        process.environment = ["SYNCLIKO_HOME": home.path(percentEncoded: false), "SYNCLIKO_RECEIVED": received.path(percentEncoded: false), "HOME": home.path(percentEncoded: false)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        let deadline = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < deadline {
            if let client = try? await open() {
                client.close()
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Missing(description: "the reference doesn't start")
    }

    func stop() async throws {
        guard let process else { return }
        self.process = nil
        process.terminate()
        while process.isRunning { try await Task.sleep(for: .milliseconds(20)) }
    }

    func end() async throws {
        try await stop()
        try? FileManager.default.removeItem(at: home)
    }

    func open() async throws -> Client { try await Client(home.appending(path: "syncliko.sock").path(percentEncoded: false)) }

    func ask(_ request: [String: JSON]) async throws -> Reply {
        let client = try await open()
        defer { client.close() }
        try await client.send(request)
        return try await client.replies.wait("an answer") { $0 }
    }

    /// Everything that happens there from now on.
    func watch() async throws -> EventLog<Reply> {
        let client = try await open()
        try await client.send(["do": "watch"])
        _ = try await client.answer("ok")
        return client.replies
    }

    func sees(_ n: Int) async throws {
        var last: Reply?
        for _ in 0..<600 {
            last = try await ask(["do": "status"])
            if last?.json["devices"]?.array.count(where: { $0["state"]?.string == "connected" }) == n { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Missing(description: "the reference isn't connected to \(n): \(String(describing: last))")
    }

    /// Its current copy becomes `text`.
    func has(_ text: String) async throws {
        for _ in 0..<600 {
            if try await ask(["do": "paste"]).text == text { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Missing(description: "the reference hasn't got “\(text)”")
    }

    private static func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let done = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0 }
        }
        guard done else { throw Missing(description: "no free port") }
        return UInt16(bigEndian: address.sin_port)
    }
}

/// A connection to the local socket: JSON, one object per line.
final class Client: Sendable {
    let replies = EventLog<Reply>()
    private let connection: NWConnection

    init(_ path: String) async throws {
        connection = NWConnection(to: .unix(path: path), using: .tcp)
        let (states, report) = AsyncStream.makeStream(of: Bool.self)
        connection.stateUpdateHandler = {
            switch $0 {
            case .ready: report.yield(true)
            case .failed, .waiting, .cancelled: report.yield(false)
            default: break
            }
        }
        connection.start(queue: DispatchQueue(label: "reference"))
        guard await states.first(where: { _ in true }) == true else {
            connection.cancel()
            throw Missing(description: "no socket")
        }
        let (lines, line) = AsyncStream.makeStream(of: Reply.self)
        Self.read(connection, Data()) { line.yield($0) }
        Task { [replies] in for await reply in lines { await replies.add(reply) } }
    }

    private static func read(_ connection: NWConnection, _ rest: Data, _ found: @escaping @Sendable (Reply) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
            var rest = rest
            if let data {
                rest.append(data)
                if data.contains(0x0A) {
                    var lines = rest.split(separator: 0x0A, omittingEmptySubsequences: false)
                    rest = Data(lines.removeLast())
                    for line in lines { if let json = try? JSONDecoder().decode(JSON.self, from: Data(line)) { found(Reply(json: json)) } }
                }
            }
            if !isComplete, error == nil { read(connection, rest, found) }
        }
    }

    func send(_ request: [String: JSON]) async throws {
        let line = try JSONEncoder().encode(request) + Data([0x0A])
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            connection.send(content: line, completion: .contentProcessed { error in if let error { done.resume(throwing: error) } else { done.resume() } })
        }
    }

    func answer(_ kind: String) async throws -> Reply {
        try await replies.wait(kind) {
            if $0.is == "error" { throw Missing(description: "\($0.json)") }
            return $0.is == kind ? $0 : nil
        }
    }

    func close() { connection.cancel() }
}
