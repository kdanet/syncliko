import Foundation
import SynclikoLocal

/// `syncliko`: talks to the app, which it starts if need be.
@main
@MainActor
struct Command {
    static func main() async {
        do throws(Failure) {
            switch try parsed() {
            case .help(let command): print(Arguments.help(command))
            case .version: print("syncliko \(Place.version)")
            case .run(let arguments):
                // The rest talks to an app that is there, or there is nothing to say.
                let starts = switch arguments.command {
                case .watch, .allow, .status, .pause, .resume: false
                default: true
                }
                try await Command(client: .open(starts: starts), isJSON: arguments.isJSON).run(arguments.command)
            }
        } catch {
            if !error.message.isEmpty { note("syncliko: \(error.message)") }
            exit(error.code)
        }
    }

    private static func parsed() throws(Failure) -> Arguments.Parsed {
        do throws(Arguments.Mistake) { return try Arguments.parse(Array(CommandLine.arguments.dropFirst())) } catch {
            let usage = Arguments.forms.first { $0.name == error.command }?.usage ?? "Usage: syncliko [OPTIONS] <COMMAND>"
            note("error: \(error.message)\n\n\(usage)\n\nFor more information, try '--help'.")
            throw Failure(2, "")
        }
    }

    let client: Client
    let isJSON: Bool

    private func run(_ command: Arguments.Command) async throws(Failure) {
        switch command {
        case .pair(let nearby, let limited): try await pair(.pair(nearby: nearby, limited: limited), limited: limited)
        case .join(nearby: false): try await pair(.join(invite: isTerminal(STDIN_FILENO) ? ask("Paste the invite from the other device: ") : answer()))
        case .join(nearby: true): try await pair(.join(key: chooseNearby()))
        case .devices: try await list(withThisMac: false)
        case .status: try await list(withThisMac: true)
        case .remove(let devices, let isSure): try await remove(devices, isSure)
        case .adopt(let devices): _ = try await client.ask(.adopt(devices))
        case .leave(let isSure):
            guard isSure || confirm("Leave the network? This device has to be paired again to come back.") else { throw Failure(6, "") }
            _ = try await client.ask(.leave)
        case .startOver(let isSure):
            guard isSure || confirm("Forget the network? All other devices have to be paired again.") else { throw Failure(6, "") }
            _ = try await client.ask(.startOver)
        case .copy(let isSecret, let to, let type): try await copy(isSecret, to, type)
        case .paste(let reveals, let noNewline): try await paste(reveals, noNewline)
        case .allow(let device, let no): _ = try await client.ask(.give(device, yes: !no))
        case .send(let files, let to): try await send(files, to)
        case .watch:
            _ = try await client.ask(.watch)
            while true {
                _ = try await client.next()
                printLine()
            }
        case .pause: _ = try await client.ask(.pause(true))
        case .resume: _ = try await client.ask(.pause(false))
        }
    }

    // MARK: - Adding a device

    private func pair(_ start: LocalRequest, limited: Bool? = nil) async throws(Failure) {
        try await client.say(start)
        while true {
            switch try await client.next() {
            case .invite(""): note("On the other device choose “Add a device” and pick this one. Waiting for 2 minutes…")
            case .invite(let link):
                if isTerminal(STDERR_FILENO) { note(QRCode.text(link), terminator: "") }
                note("Scan the code with Syncliko on your phone, or paste this into `syncliko join` or the app on another computer:\n")
                output(link + "\n")
                note("\nIt works once, for 5 minutes. Don't show it to others.")
            case .compare(let digits, let name, let os, let devices, let adds, let joinsLimited):
                // What the new device asked for, unless this side has said otherwise.
                let isServer = adds ? limited ?? joinsLimited : joinsLimited
                let consequence = isServer ? "\(adds ? "It" : "This device") joins as a server: it gets only what you send to it." : "They will share the clipboard, passwords included."
                note("\n\(name) (\(os)) shows the same code?   \(digits)\n\(devices) devices in this network then. \(consequence)")
                let yes = confirm("Pair?")
                try await client.say(.answer(yes))
                guard yes else { throw Failure(6, "not paired") }
                note("Now confirm on \(name)… This Mac may ask for Touch ID or your password, too.")
            case .done(let name): return note("Paired with \(name).")
            case .error("declined", let message): throw Failure(6, message)
            case .error(_, let message): throw Failure(1, message)
            default: break
            }
        }
    }

    private func chooseNearby() async throws(Failure) -> String {
        note("Looking for devices that are open for pairing…")
        var found: [NearbyDevice] = []
        for _ in 0..<30 {
            if case .nearby(let devices) = try await client.ask(.nearby) { found = devices }
            if !found.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        if found.isEmpty { throw Failure(5, "found none. Run `syncliko pair --nearby` or open “Add a device” there") }
        for (number, device) in found.enumerated() { note("  \(number + 1)  \(device.name)") }
        let number = found.count == 1 ? 1 : Int(ask("Which one? ")) ?? 0
        guard found.indices.contains(number - 1) else { throw Failure(2, "no such number") }
        return found[number - 1].key
    }

    // MARK: - Devices

    private func list(withThisMac: Bool) async throws(Failure) {
        let status = try await client.status()
        if isJSON { return printLine() }
        if withThisMac {
            output("\(status.name), port \(status.port)\(status.limited ? ", a server: gets only what is sent to it" : "")\(status.paused ? ", paused" : "")\n")
        }
        if status.devices.isEmpty { output("No devices yet. Add one with `syncliko pair` or `syncliko join`.\n") }
        for device in status.devices { output(device.row + "\n") }
        if !status.orphans.isEmpty {
            output("\nThese dropped out with the device that had added them. Yours? `syncliko adopt <name>`\n")
            for device in status.orphans { output(device.row + "\n") }
        }
    }

    private func remove(_ wanted: [String], _ isSure: Bool) async throws(Failure) {
        let devices = try await client.status().devices
        var gone: [DeviceInfo] = []
        for name in wanted { gone.append(try found(name, in: devices)) }
        guard let first = gone.first else { throw Failure(2, "which device?") }
        let names = gone.map(\.name), keys = gone.map(\.key)
        let added = devices.filter { $0.addedBy.map(names.contains) == true && !keys.contains($0.key) }
        if !added.isEmpty {
            note("Added by \(first.name), and staying. Remove what isn't yours along with it:")
            for device in added { note("  \(device.name) (\(device.os))") }
        }
        guard isSure || confirm("Remove \(names.joined(separator: ", "))?") else { throw Failure(6, "") }
        _ = try await client.ask(.remove(keys))
        // The others need a moment to hear of it.
        try? await Task.sleep(for: .milliseconds(700))
        let unaware = try await client.status().devices.filter { !$0.informed && !$0.limited }.map(\.name)
        if !unaware.isEmpty { note("Haven't heard yet: \(unaware.joined(separator: ", ")). Until they do, they may still send copies to it.") }
        note("Removed. It keeps what it has received; change passwords you copied if it was stolen.")
    }

    private func found(_ name: String, in devices: [DeviceInfo]) throws(Failure) -> DeviceInfo {
        do throws(DeviceNotFound) { return try devices.find(name) } catch { throw Failure(3, error.message) }
    }

    // MARK: - Clipboard and files

    private func copy(_ isSecret: Bool, _ to: [String], _ type: String?) async throws(Failure) {
        // A little more than a clip may have, so that Syncliko can say it's too much.
        let data = try input(upTo: 20 * 1_048_576 + 1)
        if data.isEmpty { throw Failure(2, "nothing to copy") }
        try await client.connected()
        let answer = try await client.ask(.copy(data, mime: type ?? imageType(data), secret: isSecret, to: to))
        if isJSON { printLine() }
        guard case .sent(let count) = answer else { return }
        // It isn't kept for them.
        if count == 0, !to.isEmpty {
            throw Failure(5, try await client.status().paused ? "syncing is paused, so nothing was sent" : "not connected, so nothing was sent: \(to.joined(separator: ", "))")
        }
        guard !isJSON, isTerminal(STDERR_FILENO) else { return }
        if count > 0 { note("Sent to \(count) device\(count == 1 ? "" : "s").") } else if try await client.status().paused {
            note("Syncing is paused, so it's only on this Mac's clipboard.")
        } else { note("Nobody is connected. It's delivered to whoever comes within 2 minutes.") }
    }

    private func imageType(_ data: Data) -> String? {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : data.starts(with: [0xFF, 0xD8, 0xFF]) ? "image/jpeg" : nil
    }

    private func paste(_ reveals: Bool, _ noNewline: Bool) async throws(Failure) {
        if isTerminal(STDERR_FILENO), try await client.status().limited { note("Waiting for your OK on one of your devices…") }
        let answer = try await client.ask(.paste())
        if isJSON { return printLine() }
        guard case .clip(let clip, _) = answer else { throw Failure(1, "unexpected answer") }
        guard isTerminal(STDOUT_FILENO) else { return output(clip.data) }
        if clip.secret, !reveals { throw Failure(7, "it's a secret. Pipe it to a program, or use --reveal") }
        if clip.kind == "image" { throw Failure(7, "it's an image (\(clip.mime), \(clip.data.count / 1024) KB). Redirect it to a file") }
        let text = harmless(String(decoding: clip.data, as: UTF8.self))
        output(text + (noNewline || text.hasSuffix("\n") ? "" : "\n"))
    }

    private func send(_ files: [String], _ to: String) async throws(Failure) {
        try await client.connected()
        let device = try found(to, in: try await client.status().devices)
        let watcher = try await Client.open(starts: false)
        _ = try await watcher.ask(.watch)
        var left: Set<String> = []
        for file in files {
            // Syncliko has another working directory.
            let path = URL(filePath: file).standardizedFileURL.path(percentEncoded: false)
            guard case .transfer(let id) = try await client.ask(.send(path: path, to: device.key)) else { throw Failure(1, "unexpected answer") }
            left.insert(id)
        }
        while !left.isEmpty {
            guard case .file(let file) = try await watcher.next(), left.contains(file.id) else { continue }
            if isJSON { watcher.printLine() }
            switch file.state {
            case "done":
                left.remove(file.id)
                if !isJSON { note("\r\(file.name): sent      ") }
            case "failed": throw Failure(1, "\(file.name): \(file.error ?? "")")
            default:
                if !isJSON, isTerminal(STDERR_FILENO) { note("\r\(file.name): \(file.size.map { $0 > 0 ? file.bytes * 100 / $0 : 0 } ?? 0) %  ", terminator: "") }
            }
        }
    }

    private func printLine() { client.printLine() }
}

extension Client {
    /// The last answer as Syncliko gave it, for programs.
    func printLine() { output(line + [0x0A]) }
}

extension DeviceInfo {
    /// Its line in a list.
    var row: String {
        let state = switch state {
        case "connected": "connected"
        case "overlay": "connected, not on this network"
        case "paused": "paused there"
        case "off": "switched off here"
        default: "away, \(ago(seen))"
        }
        return pad(harmless(name), 24) + " " + pad(harmless(os), 9) + " " + state + (limited ? ", server" : "") + (addedBy.map { ", added by \(harmless($0))" } ?? "")
    }
}

func pad(_ text: String, _ width: Int) -> String { text + String(repeating: " ", count: max(0, width - text.count)) }

/// Whatever was copied, or however a device is called, must not control the terminal.
func harmless(_ text: String) -> String {
    String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" ? "\u{FFFD}" : $0 }))
}

/// `seen` in ms since 1970.
func ago(_ seen: UInt64, now: Date = Date()) -> String {
    if seen == 0 { return "never seen" }
    let minutes = max(0, Int(now.timeIntervalSince1970 - Double(seen) / 1000) / 60)
    return switch minutes {
    case 0: "just now"
    case 1..<60: "\(minutes) min ago"
    case 60..<1440: "\(minutes / 60) h ago"
    default: "\(minutes / 1440) days ago"
    }
}

// MARK: - The terminal

func isTerminal(_ descriptor: Int32) -> Bool { isatty(descriptor) == 1 }

/// For the person. What a program may want goes to `output`.
func note(_ text: String, terminator: String = "\n") { try? FileHandle.standardError.write(contentsOf: Data((text + terminator).utf8)) }

func output(_ text: String) { output(Data(text.utf8)) }

func output(_ data: Data) {
    // Like any other tool when nobody reads on, as with `| head`.
    do { try FileHandle.standardOutput.write(contentsOf: data) } catch { exit(1) }
}

/// An answer from the terminal, or from a script.
func answer() -> String { (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

func ask(_ question: String) -> String {
    note(question, terminator: "")
    return answer()
}

func confirm(_ question: String) -> Bool { ["y", "yes", "д", "да"].contains(ask("\(question) [y/N] ").lowercased()) }

func input(upTo limit: Int) throws(Failure) -> Data {
    var data = Data()
    do {
        while data.count < limit, let more = try FileHandle.standardInput.read(upToCount: min(1 << 20, limit - data.count)), !more.isEmpty { data.append(more) }
    } catch { throw Failure(1, error.localizedDescription) }
    return data
}
