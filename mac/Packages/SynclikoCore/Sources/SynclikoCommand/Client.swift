import Foundation
import SynclikoLocal

/// Why a command didn't work. The codes, for scripts: 1 something else, 2 wrong use, 3 no such device or none at all, 4 Syncliko doesn't run,
/// 5 nobody is there, 6 the person said no, 7 not on a screen.
struct Failure: Error, Equatable {
    let code: Int32
    let message: String

    init(_ code: Int32, _ message: String) { (self.code, self.message) = (code, message) }
}

/// Where Syncliko is that this command belongs to.
struct Place {
    let socket: String
    /// The app that this program is in, with what it has to be told when it's started. Nil: it can't be started from here.
    var app: (url: URL, arguments: [String])?

    static let current = Place()

    private init() {
        let environment = ProcessInfo.processInfo.environment, app = Self.app(around: Self.program)
        // As on Linux: a second instance, for tests.
        if let home = environment["SYNCLIKO_HOME"], !home.isEmpty {
            socket = URL(filePath: home, directoryHint: .isDirectory).appending(path: LocalSocket.name).path(percentEncoded: false)
            #if DEBUG
            if let app, let pasteboard = environment["SYNCLIKO_PASTEBOARD"] { self.app = (app, ["-SynclikoTestFolder", home, "-SynclikoPasteboard", pasteboard]) }
            #endif
            return
        }
        guard let app, let bundle = Bundle(url: app) else {
            // Copied out of the app, or just built. It must not guess whose clipboard it is to talk to.
            socket = ""
            return
        }
        socket = URL.applicationSupportDirectory.appending(path: LocalSocket.folder(of: bundle.bundleIdentifier)).appending(path: LocalSocket.name).path(percentEncoded: false)
        self.app = (app, [])
    }

    static var version: String {
        app(around: program).flatMap { Bundle(url: $0) }?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "(development)"
    }

    /// This very file, also when it was called through a link in /usr/local/bin.
    private static var program: URL {
        var size: UInt32 = 0
        _NSGetExecutablePath(nil, &size)
        var path = [CChar](repeating: 0, count: Int(size))
        _NSGetExecutablePath(&path, &size)
        return path.withUnsafeBufferPointer { URL(filePath: String(cString: $0.baseAddress!)) }.resolvingSymlinksInPath()
    }

    /// Syncliko.app for Syncliko.app/Contents/Helpers/syncliko.
    static func app(around program: URL) -> URL? {
        let helpers = program.deletingLastPathComponent(), contents = helpers.deletingLastPathComponent(), app = contents.deletingLastPathComponent()
        return helpers.lastPathComponent == "Helpers" && contents.lastPathComponent == "Contents" && app.pathExtension == "app" ? app : nil
    }
}

/// Talks to the app.
@MainActor
final class Client {
    private let connection: LocalConnection
    /// The app was started for this command, so its devices need a moment to connect.
    let hasStarted: Bool
    /// The last answer, as it came.
    private(set) var line = Data()

    private init(_ connection: LocalConnection, hasStarted: Bool) { (self.connection, self.hasStarted) = (connection, hasStarted) }

    static func open(_ place: Place = .current, starts: Bool) async throws(Failure) -> Client {
        if let connection = try? LocalConnection.connect(place.socket) { return Client(connection, hasStarted: false) }
        guard starts, let app = place.app else { throw Failure(4, "Syncliko isn't running; open the app") }
        try start(app.url, app.arguments)
        // Nobody tells us when the socket is there. macOS may ask about the Keychain first.
        for _ in 0..<200 {
            try? await Task.sleep(for: .milliseconds(100))
            if let connection = try? LocalConnection.connect(place.socket) { return Client(connection, hasStarted: true) }
        }
        throw Failure(4, "Syncliko doesn't answer; quit it and open it again")
    }

    /// In the background and without its windows.
    private static func start(_ app: URL, _ arguments: [String]) throws(Failure) {
        let open = Process()
        open.executableURL = URL(filePath: "/usr/bin/open")
        open.arguments = ["-g", "-j"] + (arguments.isEmpty ? [] : ["-n"]) + [app.path(percentEncoded: false), "--args", "-SynclikoQuiet", "YES"] + arguments
        open.standardOutput = FileHandle.nullDevice
        open.standardError = FileHandle.nullDevice
        do { try open.run() } catch { throw Failure(4, "Syncliko can't be started: \(error.localizedDescription)") }
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw Failure(4, "Syncliko can't be started; is anybody logged in on this Mac?") }
    }

    func say(_ request: LocalRequest) async throws(Failure) { guard await connection.send(request) else { throw Failure(1, "Syncliko has quit") } }

    func next() async throws(Failure) -> LocalAnswer {
        guard let line = await connection.next() else { throw Failure(1, "Syncliko has quit") }
        self.line = line
        do { return try LocalJSON.decode(LocalAnswer.self, line) } catch { throw Failure(1, "unexpected answer: \(LocalJSON.text(error))") }
    }

    func ask(_ request: LocalRequest) async throws(Failure) -> LocalAnswer {
        try await say(request)
        let answer = try await next()
        guard case .error(let code, let message) = answer else { return answer }
        throw switch code {
        case "nobody", "noAnswer": Failure(5, message)
        case "declined": Failure(6, message)
        case "noDevice": Failure(3, message)
        default: Failure(1, message)
        }
    }

    func status() async throws(Failure) -> LocalStatus {
        guard case .status(let status) = try await ask(.status) else { throw Failure(1, "unexpected answer") }
        return status
    }

    /// If the app has just been started, gives the devices a moment to connect.
    func connected() async throws(Failure) {
        guard hasStarted else { return }
        for attempt in 0..<50 {
            let devices = try await status().devices
            if devices.isEmpty { throw Failure(3, "no devices yet; pair one with `syncliko pair` or `syncliko join`") }
            if devices.contains(where: \.isConnected) {
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
