import Foundation
import Synchronization
import SynclikoLocal
import Testing

/// Lines as linux/crates/cli/src/api.rs writes them.
struct ProtocolTests {
    private func object(_ line: Data) throws -> NSDictionary { try #require(try JSONSerialization.jsonObject(with: line) as? NSDictionary) }

    private func matches<T: Codable & Equatable>(_ message: T, _ json: String) throws {
        #expect(try LocalJSON.decode(T.self, Data(json.utf8)) == message)
        let line = try LocalJSON.line(message)
        #expect(line.last == 0x0A && !line.dropLast().contains(0x0A))
        #expect(try object(line) == object(Data(json.utf8)))
    }

    @Test func requests() throws {
        let all: [(LocalRequest, String)] = [
            (.status, #"{"do":"status"}"#),
            (.pair(nearby: true, limited: false), #"{"do":"pair","nearby":true,"limited":false}"#),
            (.pair(), #"{"do":"pair","nearby":false,"limited":null}"#),
            (.join(invite: "syncliko://pair/ABC"), #"{"do":"join","invite":"syncliko://pair/ABC","key":null,"limited":null}"#),
            (.join(key: "k", limited: true), #"{"do":"join","invite":null,"key":"k","limited":true}"#),
            (.answer(true), #"{"do":"answer","yes":true}"#),
            (.nearby, #"{"do":"nearby"}"#),
            (.remove(["a", "b"]), #"{"do":"remove","keys":["a","b"]}"#),
            (.adopt(["a"]), #"{"do":"adopt","keys":["a"]}"#),
            (.leave, #"{"do":"leave"}"#),
            (.startOver, #"{"do":"startOver"}"#),
            (.turn("a", on: false), #"{"do":"switch","key":"a","on":false}"#),
            (.pause(true), #"{"do":"pause","on":true}"#),
            (.copy(Data("привет".utf8), mime: "image/png", secret: true, to: ["vps"]), #"{"do":"copy","data":"0L/RgNC40LLQtdGC","mime":"image/png","secret":true,"to":["vps"]}"#),
            (.paste(ask: true), #"{"do":"paste","ask":true}"#),
            (.give("a", yes: false), #"{"do":"give","key":"a","yes":false}"#),
            (.send(path: "/tmp/a b/ё.txt", to: "a"), #"{"do":"send","path":"/tmp/a b/ё.txt","to":"a"}"#),
            (.allowFile("1"), #"{"do":"allowFile","id":"1"}"#),
            (.cancelFile("1"), #"{"do":"cancelFile","id":"1"}"#),
            (.watch, #"{"do":"watch"}"#),
        ]
        for (request, json) in all { try matches(request, json) }
        // What may be left out.
        #expect(try LocalJSON.decode(LocalRequest.self, Data(#"{"do":"pair"}"#.utf8)) == .pair())
        #expect(try LocalJSON.decode(LocalRequest.self, Data(#"{"do":"join"}"#.utf8)) == .join())
        #expect(try LocalJSON.decode(LocalRequest.self, Data(#"{"do":"copy","data":"aGk="}"#.utf8)) == .copy(Data("hi".utf8)))
        #expect(try LocalJSON.decode(LocalRequest.self, Data(#"{"do":"paste","new":1}"#.utf8)) == .paste())
    }

    @Test func answers() throws {
        let clip = ClipInfo(id: "1", kind: "url", mime: "text/uri-list", secret: false, copiedAt: 1_800_000_000_123, from: "Pixel", data: Data("https://a.b/c".utf8))
        let clipJSON = #""id":"1","kind":"url","mime":"text/uri-list","secret":false,"copiedAt":1800000000123,"from":"Pixel","data":"aHR0cHM6Ly9hLmIvYw==""#
        let device = DeviceInfo(key: "k", name: "vps", os: "linux", state: "away", limited: true, addedBy: "Mac", seen: 5, on: true, informed: false, networks: ["n"])
        let deviceJSON = #"{"key":"k","name":"vps","os":"linux","state":"away","limited":true,"addedBy":"Mac","seen":5,"on":true,"informed":false,"networks":["n"]}"#
        let all: [(LocalAnswer, String)] = [
            (.ok, #"{"is":"ok"}"#),
            (.error(code: "nobody", message: "no"), #"{"is":"error","message":"no","code":"nobody"}"#),
            (.status(LocalStatus(key: "m", name: "Mac", port: 47833, paused: false, limited: false, networks: ["n"], devices: [device], orphans: [])),
             #"{"is":"status","key":"m","name":"Mac","port":47833,"paused":false,"limited":false,"networks":["n"],"devices":[\#(deviceJSON)],"orphans":[]}"#),
            (.invite("syncliko://pair/A"), #"{"is":"invite","url":"syncliko://pair/A"}"#),
            (.compare(digits: "123 456", name: "Pixel", os: "android", devices: 2, adds: true, limited: false),
             #"{"is":"compare","digits":"123 456","name":"Pixel","os":"android","devices":2,"adds":true,"limited":false}"#),
            (.done(name: "Pixel"), #"{"is":"done","name":"Pixel"}"#),
            (.nearby([NearbyDevice(key: "k", name: "Fedora")]), #"{"is":"nearby","devices":[["k","Fedora"]]}"#),
            (.sent(devices: 3), #"{"is":"sent","devices":3}"#),
            (.transfer(id: "1"), #"{"is":"transfer","id":"1"}"#),
            (.clip(clip, apply: true), #"{"is":"clip",\#(clipJSON),"apply":true}"#),
            (.changed, #"{"is":"changed"}"#),
            (.offered(clip), #"{"is":"offered",\#(clipJSON)}"#),
            (.asked(key: "k", name: "vps"), #"{"is":"asked","key":"k","name":"vps"}"#),
            (.file(FileInfo(id: "1", peer: "k", name: "a.txt", size: nil, bytes: 7, sending: false, state: "failed", error: "cancelled")),
             #"{"is":"file","id":"1","peer":"k","name":"a.txt","size":null,"bytes":7,"sending":false,"state":"failed","path":null,"error":"cancelled"}"#),
            (.joined(name: "a", by: "b"), #"{"is":"joined","name":"a","by":"b"}"#),
            (.removed(by: "b"), #"{"is":"removed","by":"b"}"#),
            (.delivered(id: "1", to: "b"), #"{"is":"delivered","id":"1","to":"b"}"#),
            (.notice("hm"), #"{"is":"notice","message":"hm"}"#),
        ]
        for (answer, json) in all { try matches(answer, json) }
        // The one that has added itself has nobody to name, and the field is left out.
        var first = device
        first.addedBy = nil
        #expect(try object(LocalJSON.line(first))["addedBy"] == nil)
    }

    @Test func nonsense() {
        for line in ["", "hi", "[]", "{}", #"{"do":"fly"}"#, #"{"do":"copy","data":"not base64!"}"#, #"{"do":"answer"}"#, #"{"do":"pause","on":"yes"}"#] {
            do {
                _ = try LocalJSON.decode(LocalRequest.self, Data(line.utf8))
                Issue.record("\(line) was understood")
            } catch { #expect(!LocalJSON.text(error).isEmpty) }
        }
    }

    @Test func findingDevices() throws {
        let devices = [
            DeviceInfo(key: "AAAA1111", name: "Pixel", os: "", state: ""), DeviceInfo(key: "BBBB2222", name: "Pixel Fold", os: "", state: ""),
            DeviceInfo(key: "CCCC3333", name: "Галакси", os: "", state: ""),
        ]
        #expect(try devices.find("pixel").key == "AAAA1111") // the whole name goes before a part of one
        #expect(try devices.find("fold").key == "BBBB2222")
        #expect(try devices.find("галакси").key == "CCCC3333")
        #expect(try devices.find("CCCC").key == "CCCC3333")
        #expect(throws: DeviceNotFound(message: "no device called “CCC”")) { try devices.find("CCC") }
        #expect(throws: DeviceNotFound.self) { try devices.find("pix") }
    }
}

@Suite(.serialized) final class SocketTests {
    /// Short: a socket's path has at most 103 bytes.
    private let folder: URL
    private var path: String { folder.appending(path: LocalSocket.name).path(percentEncoded: false) }

    init() throws {
        var template = Array("/tmp/slk.XXXXXX".utf8CString)
        folder = URL(filePath: String(cString: try #require(mkdtemp(&template))), directoryHint: .isDirectory)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Answers every copy with its size and hangs up at nonsense.
    private func echo() throws -> LocalListener {
        try LocalListener(path) { connection in
            Task {
                while let line = await connection.next() {
                    guard case .copy(let data, _, _, _)? = try? LocalJSON.decode(LocalRequest.self, line) else { break }
                    await connection.send(LocalAnswer.sent(devices: data.count))
                }
                connection.close()
            }
        }
    }

    @Test func aConversation() async throws {
        let listener = try echo()
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path(percentEncoded: false))[.posixPermissions] as? Int == 0o700)
        let (one, two) = (try LocalConnection.connect(path), try LocalConnection.connect(path))
        // As big as a clip can be, and two at once.
        for (connection, count) in [(one, 3), (two, 20 * 1_048_576), (one, 0)] {
            #expect(await connection.send(LocalRequest.copy(Data(count: count))))
            let line = try #require(await connection.next())
            #expect(try LocalJSON.decode(LocalAnswer.self, line) == .sent(devices: count))
        }
        await one.send(LocalRequest.status)
        #expect(await one.next() == nil)
        two.close()
        listener.stop()
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(throws: LocalSocket.Failure.self) { try LocalConnection.connect(path) }
    }

    @Test func onlyOneListens() throws {
        let first = try echo()
        #expect(throws: LocalSocket.Failure.inUse) { try echo() }
        // One that crashed leaves its socket behind.
        first.stop()
        FileManager.default.createFile(atPath: path, contents: nil)
        let second = try echo()
        // Another one has taken the place: it isn't ours to remove.
        try FileManager.default.removeItem(atPath: path)
        let third = try echo()
        second.stop()
        #expect(FileManager.default.fileExists(atPath: path))
        third.stop()
    }

    @Test func aPathThatIsTooLong() {
        #expect(throws: LocalSocket.Failure.pathTooLong) { try LocalConnection.connect("/tmp/" + String(repeating: "x", count: 100)) }
    }
}
