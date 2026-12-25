import AppKit
import SynclikoLocal
import SynclikoNetwork
import SynclikoProtocol

/// Where this copy of the app keeps its things. The installed app and a Debug build have different bundle ids and
/// share nothing: not the folder, not the key in the Keychain, not the usual port.
enum AppEnvironment {
    static let isDebugBuild = Bundle.main.bundleIdentifier != LocalSocket.installedApp
    /// In Application Support.
    static let folder = isUnderTest ? "Syncliko Test" : LocalSocket.folder(of: Bundle.main.bundleIdentifier)
    static let keychainService = isDebugBuild ? "com.syncliko.identity.debug" : "com.syncliko.identity"
    static let defaultPort: UInt16 = isDebugBuild ? SynclikoProtocol.defaultPort + 1 : SynclikoProtocol.defaultPort

    // The same for the network of devices (version 2 of the protocol). Tests have a key and a port of their own, too.
    static let networkKeychainService = isUnderTest ? "com.syncliko.network.test" : isDebugBuild ? "com.syncliko.network.debug" : "com.syncliko.network"
    /// Nil: the usual one, or the one of last time.
    static let networkPort: UInt16? = isUnderTest ? NetworkProtocol.defaultPort + 2 : isDebugBuild ? NetworkProtocol.defaultPort + 1 : nil
    static var networkState: URL { PrivateFolder.make(folder).appendingPathComponent("network.json") }

    /// Where the command line finds this app.
    static var socket: String { (testFolder ?? PrivateFolder.make(folder)).appending(path: LocalSocket.name).path(percentEncoded: false) }

    /// End-to-end tests of the command line run the app without its windows and its icon, on 127.0.0.1, with everything it keeps in
    /// this folder (`-SynclikoTestFolder /tmp/x`, together with a clipboard of their own).
    static var testFolder: URL? {
        #if DEBUG
        if isUnderTest, let path = UserDefaults.standard.string(forKey: "SynclikoTestFolder") { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return nil
    }

    /// The clipboard to sync. End-to-end tests of Debug builds can name one of their own
    /// (`-SynclikoPasteboard syncliko-test`), so they neither read nor overwrite what the user copied.
    static var pasteboard: NSPasteboard { testPasteboard ?? .general }

    /// In such a test the app doesn't announce itself on the network either.
    static var isUnderTest: Bool { testPasteboard != nil }

    /// Where received files go. End-to-end tests name a folder of their own (`-SynclikoReceiveFolder /tmp/received`).
    static var downloads: URL {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "SynclikoReceiveFolder") { return URL(fileURLWithPath: path, isDirectory: true) }
        // Otherwise snapshots leave what they receive next to the pictures.
        if let folder = Snapshot.directory { return URL(fileURLWithPath: folder, isDirectory: true).appending(path: "received", directoryHint: .isDirectory) }
        if let testFolder { return testFolder.appending(path: "received", directoryHint: .isDirectory) }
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
