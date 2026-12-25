import AppKit
import Foundation
import Synchronization
import Testing
@testable import SynclikoNetwork

/// `syncliko`, the program, from end to end: the same steps against the service on Linux, whose local API is the model for ours, and against the app.
/// For the app: SYNCLIKO_TEST_APP=<a Debug build of Syncliko.app>. It runs without windows, on 127.0.0.1, with keys in memory, a clipboard of its
/// own and everything else in a folder in /tmp.
@Suite(.serialized) struct CommandTests {
    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: Reference.program.path(percentEncoded: false)), "linux/target/debug/syncliko isn't built"))
    func theServiceOnLinux() async throws {
        let service = try await Reference()
        try await steps(CommandLineTool(home: service.home), received: service.received, name: "Rust", app: nil)
        try await service.end()
    }

    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func theApp() async throws {
        let app = try await AppUnderTest()
        #expect(try FileManager.default.attributesOfItem(atPath: app.home.appending(path: "syncliko.sock").path(percentEncoded: false))[.posixPermissions] as? Int == 0o600)
        try await steps(app.tool, received: app.home.appending(path: "received"), name: app.name, app: app)
        app.end()
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: Reference.program.path(percentEncoded: false)), "linux/target/debug/syncliko isn't built"))
    func aServerOnLinux() async throws {
        let service = try await Reference()
        try await serverSteps(CommandLineTool(home: service.home), at: service.port, received: service.received)
        try await service.end()
    }

    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func aServerWithTheApp() async throws {
        let app = try await AppUnderTest()
        let port = try #require(try await app.tool.json(["status"]).json["port"]?.int)
        try await serverSteps(app.tool, at: UInt16(port), received: app.home.appending(path: "received"))
        app.end()
    }

    /// A phone with 0.5 is a device like any other.
    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func anOldPhoneWithTheApp() async throws {
        let app = try await AppUnderTest(["-SynclikoAutoPair", "YES", "-SynclikoOldCode", "YES", "-SynclikoAutoAcceptPairing", "YES"]), tool = app.tool
        let code = app.home.appending(path: "old-code")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: code.path) { try await Task.sleep(for: .milliseconds(100)) }
        let phone = try OldPhone("Old Phone")
        try phone.pair(try String(contentsOf: code, encoding: .utf8))
        try await tool.sees("Old Phone", "connected")
        let device = try #require(try await tool.json(["devices"]).json["devices"]?.array.first)
        #expect(device["os"]?.string == "android" && device["networks"]?.array.isEmpty == true)

        let watch = try tool.start(["watch"])
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await tool.json(["copy"], "to an old one").json["devices"]?.int == 1)
        try await phone.gets("to an old one")
        try await watch.says(#""is":"delivered""#, on: \.out)
        // Nobody has asked for it to be taken away from the others.
        #expect(try await tool.json(["copy", "--to", "old"], "and only there").json["devices"]?.int == 1)
        try await phone.gets("and only there")
        #expect(try await tool.run(["paste"]).out == "to an old one")
        phone.copy("from an old one")
        try await tool.pastes("from an old one")
        #expect(try await tool.json(["paste"]).json["from"]?.string == "Old Phone")
        try await watch.says(#""from":"Old Phone""#, on: \.out)
        watch.stop()
        // It can't be switched off, and doesn't ask for the clipboard.
        #expect(try await tool.run(["allow", "old"]).code == 1)
        #expect(try await tool.run(["remove", "-y", "old"]).code == 0)
        #expect(try await tool.json(["devices"]).json["devices"]?.array.isEmpty == true)
        phone.stop()
        app.end()
    }

    /// Both versions at once: the app passes copies on between them, and nobody gets one twice.
    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func anOldPhoneAndTheNetwork() async throws {
        let app = try await AppUnderTest(["-SynclikoAutoPair", "YES", "-SynclikoOldCode", "YES", "-SynclikoAutoAcceptPairing", "YES"]), tool = app.tool
        let code = app.home.appending(path: "old-code")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: code.path) { try await Task.sleep(for: .milliseconds(100)) }
        let phone = try OldPhone("Old Phone"), mine = try await TestDevice("Pixel")
        try phone.pair(try String(contentsOf: code, encoding: .utf8))
        try await tool.sees("Old Phone", "connected")
        let pairing = try tool.start(["pair"])
        var invite = try await invite(from: pairing)
        invite.hosts = ["127.0.0.1"]
        await mine.node.join(.invite(invite.url))
        let count = try await mine.log.wait("digits") { if case .compare(_, _, _, let devices, _, _) = $0 { devices } else { nil } }
        #expect(count == 3, "the old phone counts, too")
        await mine.node.answer(true)
        try await tool.sees("Pixel", "connected")
        pairing.stop()

        phone.copy("from the old one")
        try await mine.gets("from the old one")
        // As if another Mac had got it from the phone as well and passed it on: it doesn't go back there.
        await mine.copy("from the old one")
        await mine.copy("from the new one")
        #expect(try await phone.next() == "from the new one")
        try await tool.pastes("from the new one")

        // Nobody watches the clipboard during a pause. What was copied there then isn't replaced by what the others copied.
        #expect(try await tool.run(["pause"]).code == 0)
        try await mine.until("paused there") { $0.devices.first?.link == .paused }
        await mine.copy("during the pause")
        app.pasteboard.clearContents()
        app.pasteboard.setString("copied here", forType: .string)
        #expect(try await tool.run(["resume"]).code == 0)
        try await mine.until("no longer paused") { $0.devices.first.map { if case .connected = $0.link { true } else { false } } == true }
        try await Task.sleep(for: .seconds(1))
        #expect(app.pasteboard.string(forType: .string) == "copied here")
        await mine.copy("after it")
        try await tool.pastes("after it")
        #expect(try await phone.next() == "after it")
        await mine.stop()
        phone.stop()
        app.end()
    }

    /// The command starts the app if it has to, without a window.
    /// Quit and opened again, as after an update, it's still the same Mac with the same devices, those of version 1 included.
    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func theAppRemembersItsDevices() async throws {
        let options = ["-SynclikoAutoPair", "YES", "-SynclikoOldCode", "YES", "-SynclikoAutoAcceptPairing", "YES"]
        let app = try await AppUnderTest(options), tool = app.tool, code = app.home.appending(path: "old-code")
        func fingerprint() async throws -> Substring? {
            for _ in 0..<100 where !FileManager.default.fileExists(atPath: code.path) { try await Task.sleep(for: .milliseconds(100)) }
            return try String(contentsOf: code, encoding: .utf8).split(separator: "&").first { $0.hasPrefix("fp=") }
        }
        let before = (try await fingerprint(), try await tool.json(["status"]).json["key"]?.string)
        let phone = try OldPhone("Old Pixel")
        try phone.pair(String(contentsOf: code, encoding: .utf8))
        try await tool.sees("Old Pixel", "connected")
        phone.stop()
        try FileManager.default.removeItem(at: code)
        try await app.restart(options)
        #expect(try await (fingerprint(), tool.json(["status"]).json["key"]?.string) == before)
        #expect(try await tool.json(["devices"]).json["devices"]?.array.map { $0["name"]?.string } == ["Old Pixel"])
        app.end()
    }

    @Test(.enabled(if: AppUnderTest.app != nil, "SYNCLIKO_TEST_APP isn't set"))
    func theAppIsStarted() async throws {
        let app = try AppUnderTest(startedBy: ())
        #expect(try await app.tool.run(["status"]).code == 4)
        let result = try await app.tool.run(["copy"], "x")
        #expect(result.code == 3 && result.err.contains("no devices yet"), "\(result)")
        #expect(try await app.tool.run(["status"]).out.hasPrefix("Test Mac, port "))
        app.end()
    }

    @Test func nobodyThere() async throws {
        let tool = CommandLineTool(home: URL(filePath: "/tmp/slk-nobody", directoryHint: .isDirectory))
        for command in [["status"], ["copy"], ["watch"]] {
            let result = try await tool.run(command, "x")
            #expect(result.code == 4 && result.out.isEmpty && result.err.contains("isn't running"))
        }
        #expect(try await tool.run(["fly"]).code == 2)
        let help = try await tool.run(["--help"])
        #expect(help.code == 0 && help.out.contains("start-over"))
    }

    // MARK: - The steps

    private func steps(_ tool: CommandLineTool, received: URL, name: String, app: AppUnderTest?) async throws {
        let mine = try await TestDevice("Pixel")
        #expect(try await tool.run(["devices"]).out == "No devices yet. Add one with `syncliko pair` or `syncliko join`.\n")

        // A code that is given up on is dead.
        let abandoned = try tool.start(["pair"])
        var dead = try await invite(from: abandoned)
        abandoned.stop()
        dead.hosts = ["127.0.0.1"]
        try await Task.sleep(for: .milliseconds(300))
        await mine.node.join(.invite(dead.url))
        await #expect(throws: PairingFailure.self) { try await mine.digits() }

        // No, and then yes.
        for yes in [false, true] {
            let pairing = try tool.start(["pair"])
            var invite = try await invite(from: pairing)
            invite.hosts = ["127.0.0.1"]
            await mine.node.join(.invite(invite.url))
            let digits = try await mine.digits()
            try await pairing.says("Pixel (test) shows the same code?   \(digits)\n2 devices in this network then. They will share the clipboard, passwords included.\nPair? [y/N] ")
            if yes { await mine.node.answer(true) }
            pairing.type(yes ? "y\n" : "n\n")
            let result = try await pairing.end()
            if yes {
                #expect(result.code == 0 && result.err.hasSuffix("Paired with Pixel.\n"))
                try await mine.paired()
            } else {
                #expect(result.code == 6 && result.err.hasSuffix("not paired\n"))
                #expect(try await mine.failure() == .declined)
            }
        }
        try await mine.sees(1)
        try await tool.sees("Pixel", "connected")

        // Who is there.
        #expect(try await tool.run(["devices"]).out == "Pixel" + String(repeating: " ", count: 20) + "test" + String(repeating: " ", count: 6) + "connected, added by \(name)\n")
        if app == nil {
            // Word for word what the program there says.
            let theirs = CommandLineTool(program: Reference.program, home: tool.home)
            for command in [["devices"], ["status"], ["remove", "nobody"], ["send", "--to", "pixel", "nothing"], ["copy", "--to", "nobody"], ["remove"], ["leave"], ["remove", "pixel"]] {
                let (a, b) = (try await tool.run(command, "x\n"), try await theirs.run(command, "x\n"))
                #expect(a.code == b.code && a.out == b.out && a.err == b.err, "\(command)")
            }
            #expect(try await tool.json(["devices"]).json == theirs.json(["devices"]).json)
        }
        let list = try await tool.json(["devices"])
        #expect(list.is == "status" && list.json["name"]?.string == name && list.json["paused"]?.bool == false)
        let device = try #require(list.json["devices"]?.array.first)
        #expect(device["key"]?.string == mine.key.description && device["networks"]?.array.count == 1 && device["on"]?.bool == true && device["seen"]?.int ?? 0 > 0)
        #expect(try await tool.run(["status"]).out.hasPrefix("\(name), port "))

        try await clips(tool, mine, app)
        try await files(tool, mine, received)

        // A pause, and the end.
        #expect(try await tool.run(["pause"]).code == 0)
        #expect(try await tool.run(["status"]).out.contains(", paused\n"))
        #expect(try await tool.json(["copy"], "in a pause").json["devices"]?.int == 0)
        let unsent = try await tool.run(["copy", "--to", "pixel"], "x")
        #expect(unsent.code == 5 && unsent.err.contains("paused"))
        #expect(try await tool.run(["resume"]).code == 0)
        try await mine.until("no longer paused") { $0.devices.first.map { if case .connected = $0.link { true } else { false } } == true }
        #expect(try await tool.run(["copy"], "after it").code == 0)
        try await mine.gets("after it")
        let refused = try await tool.run(["remove", "Pixel"], "n\n")
        #expect(refused.code == 6 && refused.err.contains("Remove Pixel? [y/N]"))
        #expect(try await tool.run(["remove", "-y", "nobody"]).code == 3)
        #expect(try await tool.run(["remove", "-y"]).code == 2)
        let removal = try await tool.run(["remove", "-y", "pix"])
        #expect(removal.code == 0 && removal.err.contains("Removed. It keeps what it has received"))
        try await mine.log.wait("the news") { if case .removed(let by) = $0, by == name { () } else { nil } }
        #expect(try await tool.json(["devices"]).json["devices"]?.array.isEmpty == true)

        // The other way round: the invite comes from there.
        let other = try await TestDevice("Laptop")
        var theirs = try await other.node.openPairing()
        theirs.hosts = ["127.0.0.1"]
        let joining = try tool.start(["join"])
        joining.type(theirs.url + "\n")
        let digits = try await other.digits()
        try await joining.says("Laptop (test) shows the same code?   \(digits)")
        await other.node.answer(true)
        joining.type("y\n")
        let joined = try await joining.end()
        // Its own network is still there, without anybody else in it. That isn't one to stay in on Linux, and not here either.
        #expect(joined.code == 0 || joined.err.contains("different networks"), "\(joined)")
        #expect(try await tool.run(["leave"], "\n").code == 6)
        #expect(try await tool.run(["leave", "-y"]).code == 0)
        #expect(try await tool.run(["start-over", "-y"]).code == 0)
        #expect(try await tool.json(["status"]).json["networks"]?.array.isEmpty == true)
        let wrong = try await tool.run(["join"], "https://example.com\n")
        #expect(wrong.code == 1 && wrong.err.contains("this isn't a Syncliko invite"))
        await mine.stop()
        await other.stop()
    }

    /// A server gets only what it is given, and what comes from there needs an OK.
    private func serverSteps(_ tool: CommandLineTool, at port: UInt16, received: URL) async throws {
        let server = try await TestDevice("vps-1", headless: true)
        let me = try #require(DeviceKey(try await tool.json(["status"]).json["key"]?.string ?? ""))
        // Without an invite: it finds this one.
        let pairing = try tool.start(["pair", "--nearby"])
        try await pairing.says("Waiting for 2 minutes…\n")
        await server.node.joinForTest(me, at: port)
        try await pairing.says("vps-1 (test) shows the same code?   \(server.digits())\n2 devices in this network then. It joins as a server: it gets only what you send to it.")
        await server.node.answer(true)
        pairing.type("y\n")
        #expect(try await pairing.end().code == 0)
        try await tool.sees("vps-1", "connected")
        #expect(try await tool.run(["devices"]).out.contains("connected, server"))

        let watch = try tool.start(["watch"])
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await tool.json(["copy", "--to", "vps"], "for the server").json["devices"]?.int == 1)
        try await server.gets("for the server")
        #expect(try await tool.json(["copy"], "a password").json["devices"]?.int == 0)
        #expect(await server.node.ask())
        try await watch.says(#""is":"asked""#, on: \.out)
        #expect(try await tool.run(["allow", "vps-1", "--no"]).code == 0)
        try await server.log.wait("a no") { if case .refused = $0 { () } else { nil } }
        #expect(await server.node.ask())
        // The question comes to the app first.
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await tool.run(["allow", "vps-1"]).code == 0)
        try await server.gets("a password")

        await server.copy("rm -rf")
        try await watch.says(#""is":"offered""#, on: \.out)
        #expect(try await tool.run(["paste"]).out == "a password")
        // Files, too. The command line has no command for them, but the API does.
        let file = server.folder.appending(path: "backup.log")
        try Data("log".utf8).write(to: file)
        let ids = try await [server.node.sendFile(file, to: me), server.node.sendFile(file, to: me)]
        let client = try await Client(tool.home.appending(path: "syncliko.sock").path(percentEncoded: false))
        try await watch.says("\"id\":\"\(ids[0])\"", on: \.out)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!FileManager.default.fileExists(atPath: received.appending(path: "backup.log").path))
        try await client.send(["do": "allowFile", "id": .string(ids[0])])
        _ = try await client.answer("ok")
        try await watch.says(#""state":"done""#, on: \.out)
        #expect(try Data(contentsOf: received.appending(path: "backup.log")) == Data("log".utf8))
        try await client.send(["do": "cancelFile", "id": .string(ids[1])])
        _ = try await client.answer("ok")
        await server.stop()
        try await tool.sees("vps-1", "away")
        #expect(try await tool.run(["copy", "--to", "vps"], "x").code == 5)
        // Nonsense gets an answer, and the conversation goes on.
        try await client.send(["do": "dance"])
        #expect(try await client.replies.wait("an error") { $0.is == "error" ? $0.json["code"]?.string : nil } == "badRequest")
        try await client.send(["do": "switch", "key": "vps-1", "on": false])
        _ = try await client.answer("ok")
        try await tool.sees("vps-1", "off")
        client.close()
        watch.stop()
    }

    private func invite(from pairing: RunningCommand) async throws -> NetworkInvite {
        try await pairing.says("It works once, for 5 minutes.")
        return try #require(NetworkInvite(pairing.out.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func clips(_ tool: CommandLineTool, _ mine: TestDevice, _ app: AppUnderTest?) async throws {
        let watch = try tool.start(["watch"])
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await tool.json(["copy"], "привет\n").json["devices"]?.int == 1)
        try await mine.gets("привет\n")
        #expect(try await tool.run(["paste"]).out == "привет\n")
        if let app { #expect(app.pasteboard.string(forType: .string) == "привет\n") }

        await mine.copy("https://example.com/a?b=c")
        try await tool.pastes("https://example.com/a?b=c")
        let link = try await tool.json(["paste"])
        #expect(link.json["kind"]?.string == "url" && link.json["from"]?.string == "Pixel" && link.json["secret"]?.bool == false)
        try await watch.says(#""from":"Pixel""#, on: \.out)
        watch.stop()
        #expect(watch.out.split(separator: "\n").allSatisfy { (try? JSONDecoder().decode(JSON.self, from: Data($0.utf8)))?["is"] != nil })

        // On a terminal: a secret isn't shown, nothing gets to control it, and a line is ended.
        #expect(try await tool.run(["copy", "--secret"], "hunter2").code == 0)
        try await mine.log.wait("a secret") { if case .clip(let clip, _, apply: true) = $0, clip.text == "hunter2", clip.isSensitive { () } else { nil } }
        let hidden = try await tool.run(["paste"], onTerminal: true)
        #expect(hidden.code == 7 && !hidden.out.contains("hunter2"))
        #expect(try await tool.run(["paste", "--reveal"], onTerminal: true).out == "hunter2\r\n")
        #expect(try await tool.run(["paste", "--reveal", "-n"], onTerminal: true).out == "hunter2")
        #expect(try await tool.run(["paste"]).out == "hunter2")
        #expect(try await tool.run(["copy"], "a\u{1B}[2Jb").code == 0)
        #expect(try await tool.run(["paste"], onTerminal: true).out == "a\u{FFFD}[2Jb\r\n")

        // Pictures, as they are.
        let png = picture()
        #expect(try await tool.run(["copy"], png).code == 0)
        #expect(try await mine.getsImage().content == png)
        #expect(try await tool.run(["paste"]).data == png)
        #expect(try await tool.run(["paste"], onTerminal: true).code == 7)
        #expect(try await tool.run(["copy"], Data([0xFF, 0xFE, 0x00, 0x80])).code == 1)
        #expect(try await tool.run(["copy"], "").code == 2)

        #expect(try await tool.run(["copy", "--to", "nobody"], "x").code == 3)
        #expect(try await tool.run(["copy", "--to", "Pixel"], "only for you").code == 0)
        try await mine.gets("only for you")
        // It didn't take the place of what was copied last.
        if app != nil { #expect(try await tool.run(["paste"]).data == png) }
    }

    private func files(_ tool: CommandLineTool, _ mine: TestDevice, _ received: URL) async throws {
        let folder = mine.folder.appending(path: "to send"), content = image(3_000_001)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try content.write(to: folder.appending(path: "отчёт.bin"))
        try Data("b".utf8).write(to: folder.appending(path: "-b.txt"))
        let sent = try await tool.run(["send", "--to", "pixel", "отчёт.bin", "--", "-b.txt"], in: folder)
        #expect(sent.code == 0 && sent.err.contains("-b.txt: sent"), "\(sent)")
        #expect(try Data(contentsOf: mine.folder.appending(path: "received/отчёт.bin")) == content)
        #expect(try Data(contentsOf: mine.folder.appending(path: "received/-b.txt")) == Data("b".utf8))
        #expect(try await tool.run(["send", "--to", "pixel", "nothing.txt"], in: folder).code == 1)
        #expect(try await tool.run(["send", "--to", "nobody", "-b.txt"], in: folder).code == 2)
        #expect(try await tool.run(["send", "--to", "nobody", "отчёт.bin"], in: folder).code == 3)

        let watch = try tool.start(["watch"])
        try await Task.sleep(for: .milliseconds(500))
        let other = try #require(await mine.node.status().devices.first?.key)
        try await mine.node.sendFile(folder.appending(path: "отчёт.bin"), to: other)
        try await watch.says(#""state":"done""#, on: \.out)
        watch.stop()
        #expect(try Data(contentsOf: received.appending(path: "отчёт.bin")) == content)
    }

    private func picture() -> Data {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<40 { bitmap.setColor(NSColor(deviceRed: 1, green: 0, blue: 0, alpha: 1), atX: x, y: x / 2) }
        return bitmap.representation(using: .png, properties: [:])!
    }
}

// MARK: - Running it

struct CommandLineTool: Sendable {
    /// Next to these tests, unless the app brings its own.
    var program = Self.built
    let home: URL
    var environment: [String: String] = [:]

    private static let built: URL = {
        var info = Dl_info()
        dladdr(#dsohandle, &info)
        var folder = URL(filePath: String(cString: info.dli_fname)).deletingLastPathComponent()
        while folder.path != "/", !FileManager.default.isExecutableFile(atPath: folder.appending(path: "syncliko").path) { folder.deleteLastPathComponent() }
        return folder.appending(path: "syncliko")
    }()

    func start(_ arguments: [String], onTerminal: Bool = false, in folder: URL? = nil) throws -> RunningCommand {
        try RunningCommand(program, arguments, ["SYNCLIKO_HOME": home.path(percentEncoded: false), "HOME": home.path(percentEncoded: false)].merging(environment) { $1 }, onTerminal, folder)
    }

    func run(_ arguments: [String], _ input: Data, onTerminal: Bool = false, in folder: URL? = nil) async throws -> RunningCommand.Result {
        let command = try start(arguments, onTerminal: onTerminal, in: folder)
        command.type(input)
        return try await command.end()
    }

    func run(_ arguments: [String], _ input: String = "", onTerminal: Bool = false, in folder: URL? = nil) async throws -> RunningCommand.Result {
        try await run(arguments, Data(input.utf8), onTerminal: onTerminal, in: folder)
    }

    func json(_ arguments: [String], _ input: String = "") async throws -> Reply {
        let result = try await run(arguments + ["--json"], input)
        guard result.code == 0 else { throw Missing(description: "\(result)") }
        return Reply(json: try JSONDecoder().decode(JSON.self, from: result.data))
    }

    func sees(_ name: String, _ state: String) async throws {
        for _ in 0..<200 {
            if try await json(["devices"]).json["devices"]?.array.contains(where: { $0["name"]?.string == name && $0["state"]?.string == state }) == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Missing(description: "\(name) isn't \(state)")
    }

    func pastes(_ text: String) async throws {
        var last = ""
        for _ in 0..<100 {
            last = try await run(["paste"]).out
            if last == text { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw Missing(description: "“\(text)” isn't pasted but “\(last)”")
    }
}

final class RunningCommand: Sendable {
    struct Result { let code: Int32, data: Data, err: String; var out: String { String(decoding: data, as: UTF8.self) } }

    private let process = Process()
    private let input = Pipe()
    private let read = Mutex<(out: Data, err: Data, open: Int)>((Data(), Data(), 2))
    var out: String { String(decoding: read.withLock(\.out), as: UTF8.self) }
    var err: String { String(decoding: read.withLock(\.err), as: UTF8.self) }

    init(_ program: URL, _ arguments: [String], _ environment: [String: String], _ onTerminal: Bool, _ folder: URL?) throws {
        let errors = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        if let folder { process.currentDirectoryURL = folder }
        process.standardInput = input
        process.standardError = errors
        let output: FileHandle, theirs: FileHandle?
        if onTerminal {
            var ours: Int32 = 0, other: Int32 = 0
            guard openpty(&ours, &other, nil, nil, nil) == 0 else { throw Missing(description: "no terminal") }
            (output, theirs) = (FileHandle(fileDescriptor: ours, closeOnDealloc: true), FileHandle(fileDescriptor: other, closeOnDealloc: true))
            process.standardOutput = theirs
        } else {
            let pipe = Pipe()
            (output, theirs) = (pipe.fileHandleForReading, nil)
            process.standardOutput = pipe
        }
        try process.run()
        try theirs?.close()
        follow(output) { $0.out.append($1) }
        follow(errors.fileHandleForReading) { $0.err.append($1) }
    }

    private func follow(_ handle: FileHandle, _ add: @escaping @Sendable (inout (out: Data, err: Data, open: Int), Data) -> Void) {
        let queue = DispatchQueue(label: "command")
        queue.async { [self] in
            // Not FileHandle's own: it waits for all it was asked for, and a terminal ends with an error.
            var bytes = [UInt8](repeating: 0, count: 1 << 16)
            while case let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count), count > 0 { read.withLock { add(&$0, Data(bytes[..<count])) } }
            read.withLock { $0.open -= 1 }
        }
    }

    /// Without closing: `end` does.
    func type(_ text: String) { type(Data(text.utf8)) }
    func type(_ data: Data) { try? input.fileHandleForWriting.write(contentsOf: data) }

    func says(_ text: String, on output: KeyPath<RunningCommand, String> = \.err) async throws {
        for _ in 0..<600 {
            if self[keyPath: output].contains(text) { return }
            if !process.isRunning, read.withLock({ $0.open == 0 }) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard self[keyPath: output].contains(text) else { throw Missing(description: "“\(text)” wasn't said, but: \(out)\n\(err)") }
    }

    func end() async throws -> Result {
        try? input.fileHandleForWriting.close()
        for _ in 0..<1200 where process.isRunning || read.withLock({ $0.open > 0 }) { try await Task.sleep(for: .milliseconds(25)) }
        guard !process.isRunning else {
            stop()
            throw Missing(description: "it doesn't end: \(out)\n\(err)")
        }
        return Result(code: process.terminationStatus, data: read.withLock(\.out), err: err)
    }

    func stop() { process.terminate() }
}

/// A Debug build of the app in its test environment.
final class AppUnderTest {
    static let app = ProcessInfo.processInfo.environment["SYNCLIKO_TEST_APP"].map { URL(filePath: $0) }

    let home: URL
    let pasteboardName = "syncliko-test-\(UUID().uuidString)"
    var pasteboard: NSPasteboard { NSPasteboard(name: .init(pasteboardName)) }
    let name: String
    let tool: CommandLineTool
    private var process = Process()
    /// macOS remembers the hidden icon, in the settings that Debug builds share. A real one would stay without it.
    private static var settings: UserDefaults? { UserDefaults(suiteName: "com.syncliko.mac.debug") }
    private static let icon = "NSStatusItem VisibleCC Item-0"
    private let hadIcon = settings?.object(forKey: icon)

    /// Not started: the command does that.
    init(startedBy command: Void) throws {
        let app = try #require(Self.app)
        var template = Array("/tmp/slk.XXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw Missing(description: "no folder") }
        home = URL(filePath: String(cString: made), directoryHint: .isDirectory)
        tool = CommandLineTool(program: app.appending(path: "Contents/Helpers/syncliko"), home: home, environment: ["SYNCLIKO_PASTEBOARD": pasteboardName])
        name = "Test Mac"
    }

    convenience init(_ arguments: [String] = []) async throws {
        try self.init(startedBy: ())
        try await start(arguments)
    }

    private func start(_ arguments: [String] = []) async throws {
        process.executableURL = Self.app!.appending(path: "Contents/MacOS/Syncliko")
        process.arguments = ["-SynclikoTestFolder", home.path(percentEncoded: false), "-SynclikoPasteboard", pasteboardName] + arguments
        try process.run()
        for _ in 0..<200 {
            if try await tool.run(["status"]).code == 0 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        end()
        throw Missing(description: "the app doesn't answer")
    }

    /// As after an update of the app.
    func restart(_ arguments: [String] = []) async throws {
        process.terminate()
        process.waitUntilExit()
        process = Process()
        try await start(arguments)
    }

    func end() {
        if let id = listeningProcess { kill(id, SIGTERM) }
        if process.isRunning { process.terminate() }
        Self.settings?.set(hadIcon, forKey: Self.icon)
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: home)
    }

    /// Whoever answers in our folder. If the command has started it, there's no other way to know.
    private var listeningProcess: pid_t? {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: home.appending(path: "syncliko.sock").path(percentEncoded: false).utf8) }
        let isConnected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
        var id: pid_t = 0, size = socklen_t(MemoryLayout<pid_t>.size)
        return isConnected && getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &id, &size) == 0 && id > 0 ? id : nil
    }

    deinit { if process.isRunning { process.terminate() } }
}
