import AppKit
import SynclikoProtocol

/// Where this copy of the app keeps its things. The installed app and a Debug build have different bundle ids and
/// share nothing: not the folder, not the key in the Keychain, not the usual port.
enum AppEnvironment {
    static let isDebugBuild = Bundle.main.bundleIdentifier != "com.syncliko.mac"
    /// In Application Support.
    static let folder = isDebugBuild ? "Syncliko Debug" : "Syncliko"
    static let keychainService = isDebugBuild ? "com.syncliko.identity.debug" : "com.syncliko.identity"
    static let defaultPort: UInt16 = isDebugBuild ? SynclikoProtocol.defaultPort + 1 : SynclikoProtocol.defaultPort

    /// The clipboard to sync. End-to-end tests of Debug builds can name one of their own
    /// (`-SynclikoPasteboard syncliko-test`), so they neither read nor overwrite what the user copied.
    static var pasteboard: NSPasteboard { testPasteboard ?? .general }

    /// In such a test the app doesn't announce itself on the network either.
    static var isUnderTest: Bool { testPasteboard != nil }

    /// Where received files go. End-to-end tests name a folder of their own (`-SynclikoReceiveFolder /tmp/received`).
    static var downloads: URL {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "SynclikoReceiveFolder") { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }

    private static var testPasteboard: NSPasteboard? {
        #if DEBUG
        if let name = UserDefaults.standard.string(forKey: "SynclikoPasteboard") { return NSPasteboard(name: .init(name)) }
        // Snapshots press and click things, too.
        if Snapshot.directory != nil { return NSPasteboard(name: .init("syncliko-snapshot")) }
        #endif
        return nil
    }
}
