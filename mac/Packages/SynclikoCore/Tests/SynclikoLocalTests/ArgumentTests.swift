import Testing
@testable import SynclikoCommand

struct ArgumentTests {
    private func command(_ line: String) throws -> Arguments.Command {
        guard case .run(let arguments) = try Arguments.parse(line.split(separator: " ").map(String.init)) else { throw Arguments.Mistake(message: "not a command") }
        return arguments.command
    }

    private func mistake(_ line: String) -> String? {
        do throws(Arguments.Mistake) { _ = try Arguments.parse(line.split(separator: " ").map(String.init)) } catch { return error.message }
        return nil
    }

    @Test func commands() throws {
        #expect(try command("pair") == .pair(nearby: false, limited: nil))
        #expect(try command("pair --nearby --full") == .pair(nearby: true, limited: false))
        #expect(try command("pair --limited") == .pair(nearby: false, limited: true))
        #expect(try command("join --nearby") == .join(nearby: true))
        #expect(try command("devices") == .devices)
        #expect(try command("remove Pixel Fold -y") == .remove(["Pixel", "Fold"], yes: true))
        #expect(try command("remove") == .remove([], yes: false))
        #expect(try command("adopt vps") == .adopt(["vps"]))
        #expect(try command("leave --yes") == .leave(yes: true))
        #expect(try command("start-over") == .startOver(yes: false))
        #expect(try command("copy --secret --to a --to=b --type image/webp") == .copy(secret: true, to: ["a", "b"], type: "image/webp"))
        #expect(try command("copy") == .copy(secret: false, to: [], type: nil))
        #expect(try command("paste -n --reveal") == .paste(reveal: true, noNewline: true))
        #expect(try command("allow vps-1 --no") == .allow("vps-1", no: true))
        #expect(try command("send a.txt --to Pixel b.txt") == .send(["a.txt", "b.txt"], to: "Pixel"))
        #expect(try command("watch") == .watch)
        #expect(try command("status") == .status)
        #expect(try command("pause") == .pause)
        #expect(try command("resume") == .resume)
    }

    @Test func everyCommandInTheHelpWorks() throws {
        let needed = ["allow": "allow x", "send": "send x --to y"]
        for form in Arguments.forms { #expect(throws: Never.self) { try command(needed[form.name] ?? form.name) } }
    }

    @Test func jsonGoesAnywhere() throws {
        #expect(try Arguments.parse(["--json", "status"]) == .run(Arguments(isJSON: true, command: .status)))
        #expect(try Arguments.parse(["status", "--json"]) == .run(Arguments(isJSON: true, command: .status)))
        #expect(try Arguments.parse(["send", "--to", "x", "--json", "f"]) == .run(Arguments(isJSON: true, command: .send(["f"], to: "x"))))
    }

    @Test func namesThatLookLikeOptions() throws {
        #expect(try command("send --to=-x -- -a.txt --json") == .send(["-a.txt", "--json"], to: "-x"))
        #expect(try command("copy --to=a=b") == .copy(secret: false, to: ["a=b"], type: nil))
        #expect(try command("copy --to=") == .copy(secret: false, to: [""], type: nil))
    }

    @Test func helpAndVersion() throws {
        #expect(try Arguments.parse([]) == .help(nil))
        #expect(try Arguments.parse(["-h"]) == .help(nil))
        #expect(try Arguments.parse(["help"]) == .help(nil))
        #expect(try Arguments.parse(["help", "copy"]) == .help("copy"))
        #expect(try Arguments.parse(["copy", "--help"]) == .help("copy"))
        #expect(try Arguments.parse(["-V"]) == .version)
        #expect(Arguments.help("copy").contains("--type <TYPE>") && Arguments.help("copy").contains("--json"))
        for form in Arguments.forms { #expect(Arguments.help(nil).contains(form.about)) }
    }

    @Test func mistakes() {
        #expect(mistake("fly") == "unrecognized subcommand 'fly'")
        #expect(mistake("run") == "unrecognized subcommand 'run'")
        #expect(mistake("help fly") == "unrecognized subcommand 'fly'")
        #expect(mistake("--fly") == "unexpected argument '--fly' found")
        #expect(mistake("status now") == "unexpected argument 'now' found")
        #expect(mistake("pair --full --limited") == "the argument '--full' cannot be used with '--limited'")
        #expect(mistake("pair --nearby=yes") == "unexpected argument '--nearby=yes' found")
        #expect(mistake("copy --to") == "a value is required for '--to'")
        #expect(mistake("copy --to --secret") == "a value is required for '--to'")
        #expect(mistake("copy --type a --type b") == "the argument '--type' cannot be used multiple times")
        #expect(mistake("send a.txt") == "the following required arguments were not provided: --to <TO>")
        #expect(mistake("send --to x")?.hasPrefix("the following required arguments") == true)
        #expect(mistake("allow") != nil && mistake("allow a b") == "unexpected argument 'b' found")
        #expect(mistake("leave -x") == "unexpected argument '-x' found")
    }
}
