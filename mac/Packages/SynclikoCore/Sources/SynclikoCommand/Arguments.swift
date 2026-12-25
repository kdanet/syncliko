/// The arguments of `syncliko`: the same as on Linux (linux/crates/cli/src/main.rs), without what runs the service there.
struct Arguments: Equatable {
    enum Command: Equatable {
        case pair(nearby: Bool, limited: Bool?)
        case join(nearby: Bool)
        case devices
        case remove([String], yes: Bool)
        case adopt([String])
        case leave(yes: Bool)
        case startOver(yes: Bool)
        case copy(secret: Bool, to: [String], type: String?)
        case paste(reveal: Bool, noNewline: Bool)
        case allow(String, no: Bool)
        case send([String], to: String)
        case watch
        case status
        case pause
        case resume
    }

    enum Parsed: Equatable {
        case run(Arguments)
        /// Nil: about all commands.
        case help(String?)
        case version
    }

    struct Mistake: Error, Equatable {
        let message: String
        var command: String?
    }

    var isJSON = false
    var command: Command

    // MARK: - What there is

    struct Option {
        let name: String
        var short: Character?
        /// What to call its value in the help; nil if it has none.
        var value: String?
        let about: String
    }

    struct Form {
        let name: String
        let about: String
        /// What comes after the options, and how many of it.
        var operands = (name: "", count: 0...0)
        var options: [Option] = []

        var usage: String {
            "Usage: syncliko \(name)" + (options.isEmpty ? "" : " [OPTIONS]") + (operands.name.isEmpty ? "" : " \(operands.name)")
        }
    }

    private static let yes = Option(name: "yes", short: "y", about: "Don't ask")
    static let json = Option(name: "json", about: "Machine-readable output")

    static let forms = [
        Form(name: "pair", about: "Show a code that another device scans or pastes", options: [
            Option(name: "nearby", about: "Let devices on the local network find this one instead, and compare digits"),
            Option(name: "full", about: "The new device is a full one, even if it's a server"),
            Option(name: "limited", about: "The new device gets nothing by itself and can't add others"),
        ]),
        Form(name: "join", about: "Join the network of a device that shows a code. The invite is read from standard input", options: [
            Option(name: "nearby", about: "Pick a device on the local network instead"),
        ]),
        Form(name: "devices", about: "List your devices"),
        Form(name: "remove", about: "Remove a device. What it had added is listed first", operands: ("[DEVICE]...", 0...Int.max), options: [yes]),
        Form(name: "adopt", about: "Take back devices that dropped out together with the one that had added them", operands: ("[DEVICE]...", 0...Int.max)),
        Form(name: "leave", about: "Leave the network", options: [yes]),
        Form(name: "start-over", about: "Forget the network and begin a new one. The other devices have to be paired again", options: [yes]),
        Form(name: "copy", about: "Copy standard input to your devices", options: [
            Option(name: "secret", about: "It's a password or the like: hide it in lists"),
            Option(name: "to", value: "TO", about: "Only to this device"),
            Option(name: "type", value: "TYPE", about: "The type of an image, if it isn't recognised"),
        ]),
        Form(name: "paste", about: "Print what was copied last", options: [
            Option(name: "reveal", about: "Show a secret on the screen"),
            Option(name: "no-newline", short: "n", about: "Don't end with a line break on a terminal"),
        ]),
        Form(name: "allow", about: "Give the clipboard to a server that asks for it", operands: ("<DEVICE>", 1...1), options: [Option(name: "no", about: "Say no")]),
        Form(name: "send", about: "Send files to a device", operands: ("--to <TO> <FILE>...", 1...Int.max), options: [Option(name: "to", value: "TO", about: "The device")]),
        Form(name: "watch", about: "Print everything that happens"),
        Form(name: "status", about: "Whether Syncliko runs and who is connected"),
        Form(name: "pause", about: "Stop syncing until `resume`"),
        Form(name: "resume", about: "Go on syncing"),
    ]

    // MARK: - Reading them

    /// `arguments` without the name of the program.
    static func parse(_ arguments: [String]) throws(Mistake) -> Parsed {
        var rest = arguments[...], isJSON = false
        // Before the command there can be only these.
        while let first = rest.first, first.hasPrefix("-") {
            rest.removeFirst()
            switch first {
            case "--json": isJSON = true
            case "-h", "--help": return .help(nil)
            case "-V", "--version": return .version
            default: throw Mistake(message: "unexpected argument '\(first)' found")
            }
        }
        guard let name = rest.popFirst() else { return .help(nil) }
        if name == "help" {
            guard let about = rest.first else { return .help(nil) }
            guard forms.contains(where: { $0.name == about }) else { throw Mistake(message: "unrecognized subcommand '\(about)'") }
            return .help(about)
        }
        guard let form = forms.first(where: { $0.name == name }) else { throw Mistake(message: "unrecognized subcommand '\(name)'") }

        var given: Set<String> = [], values: [String: [String]] = [:], operands: [String] = [], isOver = false
        while let argument = rest.popFirst() {
            if isOver || !argument.hasPrefix("-") || argument == "-" {
                operands.append(argument)
                continue
            }
            switch argument {
            case "--": isOver = true
            case "--json": isJSON = true
            case "-h", "--help": return .help(name)
            default:
                let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let option = form.options.first(where: { parts[0] == "--\($0.name)" || $0.short.map { argument == "-\($0)" } == true }),
                      option.value != nil || parts.count == 1
                else { throw Mistake(message: "unexpected argument '\(argument)' found", command: name) }
                if option.value == nil {
                    guard given.insert(option.name).inserted else { throw Mistake(message: "the argument '--\(option.name)' cannot be used multiple times", command: name) }
                } else if parts.count == 2 { values[option.name, default: []].append(String(parts[1])) } else {
                    guard let value = rest.first, !value.hasPrefix("-") || value == "-" else { throw Mistake(message: "a value is required for '--\(option.name)'", command: name) }
                    values[option.name, default: []].append(rest.removeFirst())
                }
            }
        }
        guard operands.count <= form.operands.count.upperBound else {
            throw Mistake(message: "unexpected argument '\(operands[form.operands.count.upperBound])' found", command: name)
        }
        guard operands.count >= form.operands.count.lowerBound else { throw Mistake(message: "the following required arguments were not provided: \(form.operands.name)", command: name) }
        /// An option that makes sense only once.
        func single(_ option: String) throws(Mistake) -> String? {
            guard values[option, default: []].count < 2 else { throw Mistake(message: "the argument '--\(option)' cannot be used multiple times", command: name) }
            return values[option]?.first
        }

        let command: Command
        switch name {
        case "pair":
            if given.isSuperset(of: ["full", "limited"]) { throw Mistake(message: "the argument '--full' cannot be used with '--limited'", command: name) }
            command = .pair(nearby: given.contains("nearby"), limited: given.contains("full") ? false : given.contains("limited") ? true : nil)
        case "join": command = .join(nearby: given.contains("nearby"))
        case "devices": command = .devices
        case "remove": command = .remove(operands, yes: given.contains("yes"))
        case "adopt": command = .adopt(operands)
        case "leave": command = .leave(yes: given.contains("yes"))
        case "start-over": command = .startOver(yes: given.contains("yes"))
        case "copy": command = .copy(secret: given.contains("secret"), to: values["to"] ?? [], type: try single("type"))
        case "paste": command = .paste(reveal: given.contains("reveal"), noNewline: given.contains("no-newline"))
        case "allow": command = .allow(operands[0], no: given.contains("no"))
        case "send":
            guard let to = try single("to") else { throw Mistake(message: "the following required arguments were not provided: --to <TO>", command: name) }
            command = .send(operands, to: to)
        case "watch": command = .watch
        case "status": command = .status
        case "pause": command = .pause
        default: command = .resume
        }
        return .run(Arguments(isJSON: isJSON, command: command))
    }

    // MARK: - Help

    static func help(_ command: String?) -> String {
        func column(_ rows: [(String, String)]) -> String {
            let width = rows.map(\.0.count).max() ?? 0
            return rows.map { "  \($0)\(String(repeating: " ", count: width - $0.count))  \($1)" }.joined(separator: "\n")
        }
        func row(_ option: Option) -> (String, String) {
            ((option.short.map { "-\($0), " } ?? "    ") + "--\(option.name)" + (option.value.map { " <\($0)>" } ?? ""), option.about)
        }
        let help = Option(name: "help", short: "h", about: "Print help")
        if let form = forms.first(where: { $0.name == command }) {
            return "\(form.about)\n\n\(form.usage)\n\nOptions:\n" + column((form.options + [json, help]).map(row))
        }
        return """
        One clipboard for all your devices, without an account

        Usage: syncliko [OPTIONS] <COMMAND>

        Commands:
        \(column(forms.map { ($0.name, $0.about) }))

        Options:
        \(column([json, help, Option(name: "version", short: "V", about: "Print version")].map(row)))
        """
    }
}
