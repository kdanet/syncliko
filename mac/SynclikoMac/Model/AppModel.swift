import AppKit
import Network
import Observation
import OSLog
import ServiceManagement
import SynclikoNetwork
import SynclikoProtocol
import SynclikoTransport
import UniformTypeIdentifiers

let log = Logger(subsystem: "com.syncliko.mac", category: "app")

/// Debug-only launch flags for automated end-to-end tests, e.g.
/// `open Syncliko.app --args -SynclikoAutoPair YES -SynclikoAutoAcceptPairing YES`.
enum DebugFlags {
    #if DEBUG
    static var autoPair: Bool { UserDefaults.standard.bool(forKey: "SynclikoAutoPair") }
    static var autoAcceptPairing: Bool { UserDefaults.standard.bool(forKey: "SynclikoAutoAcceptPairing") }
    /// `autoPair` opens the code for phones with 0.5 and older.
    static var oldCode: Bool { UserDefaults.standard.bool(forKey: "SynclikoOldCode") }
    /// Sent to the first device that connects.
    static var sendFile: String? { UserDefaults.standard.string(forKey: "SynclikoSendFile") }
    #else
    static let autoPair = false
    static let autoAcceptPairing = false
    static let oldCode = false
    #endif
}

struct HistoryItem: Identifiable, Equatable {
    enum Direction: String, Codable { case sent, received }
    var id: String { clip.id }
    var clip: Clip
    let direction: Direction
    /// The device or devices at the other end; nil for a copy made here that went nowhere.
    let peerName: String?
    let date: Date
    /// Pinned clips stay when the list is cleared or grows past its limit.
    var pinned: Bool
    /// The first few hundred characters on one line. Made once: decoding a 20 MB text on every redraw to show
    /// two lines of it would stall the menu.
    let preview: String

    init(clip: Clip, direction: Direction, peerName: String?, date: Date, pinned: Bool = false) {
        self.clip = clip
        self.direction = direction
        self.peerName = peerName
        self.date = date
        self.pinned = pinned
        preview = clip.kind == .image ? "" : Self.preview(of: clip.content)
    }

    private static func preview(of content: Data) -> String {
        // A cut in the middle of a character decodes to U+FFFD at the end; drop it.
        oneLine(String(decoding: content.prefix(2_000), as: UTF8.self))
            .prefix(400)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}"))
    }

    /// With a single space for every line break, tab, no-break space or several of them.
    nonisolated static func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// `query` has to be `oneLine`, too, here and below.
    func matches(_ query: String) -> Bool {
        preview.localizedStandardContains(query) || (peerName?.localizedStandardContains(query) ?? false)
    }

    /// There is more text than `preview` has, so `matches` doesn't see all of it.
    var isLong: Bool { clip.kind != .image && (clip.content.count > 2_000 || preview.count >= 390) }

    /// The words around the first place in the whole text that has `query`. Takes a while for megabytes.
    nonisolated static func excerpt(of content: Data, around query: String) -> String? {
        let text = String(decoding: content, as: UTF8.self)
        // A line may end between two words that are looked for. For a single one, it needn't take that long.
        return excerpt(of: query.contains(" ") ? oneLine(text) : text, around: query)
    }

    private nonisolated static func excerpt(of text: String, around query: String) -> String? {
        text.localizedStandardRange(of: query).map { excerpt(of: text, around: $0) }
    }

    private nonisolated static func excerpt(of text: String, around found: Range<String.Index>) -> String {
        let start = text.index(found.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(found.upperBound, offsetBy: 200, limitedBy: text.endIndex) ?? text.endIndex
        return (start == text.startIndex ? "" : "…") + oneLine(String(text[start..<end]))
    }

    /// The same within `preview`, if `query` is too far to the right there to be seen in a row of the list.
    func excerpt(around query: String) -> String? {
        guard let found = preview.localizedStandardRange(of: query), preview.distance(from: preview.startIndex, to: found.upperBound) > 60 else { return nil }
        return Self.excerpt(of: preview, around: found)
    }

    /// The link to open, for a clip that is one.
    var link: URL? {
        guard clip.kind == .url, let text = clip.text else { return nil }
        return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func == (a: HistoryItem, b: HistoryItem) -> Bool { a.clip.id == b.clip.id && a.date == b.date && a.pinned == b.pinned }
}

/// The code for phones with Syncliko 0.5 and older. The usual one is `PairingStep.code`.
struct PairingSession: Equatable {
    let invite: PairingInvite
    let expiresAt: Date
}

enum PairingOutcome: Equatable {
    case paired(String)
    case declined
    /// The phone went away before the user confirmed.
    case failed
    /// The server isn't listening, so no phone could connect.
    case unavailable
    /// No computer was picked in time.
    case nobodyNearby
    case problem(PairingFailure)
}

@MainActor
@Observable
final class AppModel {
    enum ServerStatus: Equatable {
        case starting
        case listening(port: UInt16)
        case failed(String)
    }

    // MARK: State shown in the UI

    private(set) var status: ServerStatus = .starting
    private(set) var connectedPeers: [ConnectedPeer] = []
    /// Connected over version 1 of the protocol: phones with 0.5 and older, and newer ones until they have come over to the network.
    private(set) var paired: [PairedDevice] = []
    private(set) var history: [HistoryItem] = []
    private(set) var pairing: PairingSession?
    private(set) var pendingPairing: PairingCandidate?
    private(set) var pairingOutcome: PairingOutcome?
    private(set) var pasteboardAccess: NSPasteboard.AccessBehavior = .default
    /// Bumped on every sent/received clip; the menu bar icon animates on change.
    private(set) var activityPulse = 0
    /// Direction of the clip behind the last pulse, so the icon can run the right way.
    private(set) var lastActivity: HistoryItem.Direction = .sent
    private(set) var startupError: String?
    private(set) var loginItemStatus: SMAppService.Status = SMAppService.mainApp.status
    /// A copy made while no phone was connected; delivered when one connects (if still fresh).
    private(set) var waitingForPhone = false
    /// The user accepted a pairing request and the server is finishing it.
    private(set) var isConfirmingPairing = false
    /// Clips just deleted or cleared, for a few seconds: the menu offers to bring them back.
    private(set) var removedClips: [HistoryItem] = []
    /// Syncliko's data came from another Mac, so this one started over (see MacCheck). Until a phone is added.
    private(set) var isFromAnotherMac = false

    var isPaused = false {
        didSet {
            guard !isPreview else { return }
            settings?.set(isPaused, forKey: "paused")
            watchPasteboardIfNeeded()
            server?.setPaused(isPaused)
            // What the others copied during the pause may be older than what is on the clipboard by now, which nobody watched. It only goes to Recent.
            if !isPaused { _ = network.copied() }
            network.setPaused(isPaused)
        }
    }

    /// How many clips Recent keeps besides the pinned ones; 0 keeps none.
    var historyLimit: Int {
        didSet {
            guard historyLimit != oldValue else { return }
            settings?.set(historyLimit, forKey: "historyLimit")
            let kept = trimmed(history), ids = Set(kept.map(\.id))
            let dropped = history.filter { !ids.contains($0.id) }
            setHistory(kept)
            // Undoing a lower limit brings back both the clips and the limit they fit in.
            if !dropped.isEmpty { offerUndo(dropped, limit: oldValue) }
        }
    }
    /// The limit to go back to, if lowering it is what removed `removedClips`.
    private var undoLimit: Int?
    static let historyLimits = [0, 30, 100]

    /// Show copies marked as secret (by password managers) as dots until asked.
    var hidesSecrets: Bool {
        didSet {
            settings?.set(hidesSecrets, forKey: "hidesSecrets")
        }
    }

    var launchAtLogin: Bool {
        get { loginItemStatus == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                log.error("login item: \(error.localizedDescription, privacy: .public)")
            }
            loginItemStatus = SMAppService.mainApp.status
            if loginItemStatus == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        }
    }

    let deviceId: String
    let deviceName = LocalDevice.name
    /// New versions on GitHub Releases (see UpdateChecker).
    let updates: UpdateChecker
    /// Recent over any app (see QuickPaste).
    let quickPaste: QuickPaste
    /// Files sent and received (see FileCenter).
    let files: FileCenter
    /// The devices that Syncliko 0.6 and newer connects without a Mac in the middle (see NetworkCenter).
    let network = NetworkCenter()
    /// Quick paste offers whatever was copied here, so while it's on every copy goes to Recent, sent or not. Not if macOS
    /// asks about each reading of the clipboard: then only what a phone gets is worth a question.
    var keepsLocalCopies: Bool { !devices.isEmpty && quickPaste.isOn && historyLimit > 0 && !isPaused && pasteboardAccess == .alwaysAllow }

    /// Opens the pairing window; set by the app scene.
    var presentPairingWindow: (() -> Void)?

    // MARK: Internals

    // Nil in UI previews and tests, which keep nothing.
    private let settings: UserDefaults?
    private let deviceStore: DeviceStore?
    private let historyStore: HistoryStore?
    private var identity: TLSIdentity?
    private var server: SyncServer?
    private let pasteboard: PasteboardBridge
    private let pathMonitor = NWPathMonitor()
    private var echo = EchoGuard()
    /// The clip on the pasteboard as far as we know, for phones that reconnect, and when it got there.
    private var lastLocalClip: Clip?
    private var lastLocalAt = Date.distantPast
    /// Fingerprints of the phones that confirmed `lastLocalClip`.
    private var lastLocalDelivered: Set<Data> = []
    /// What was there before the pasteboard changed. The change may turn out to be the same content copied again.
    private var previousClip: (clip: Clip, at: Date, delivered: Set<Data>)?
    /// What was known before the last change of the pasteboard, if that came right after something temporary: a program that puts something there for
    /// a moment, such as a text expander, then brings back what was there. That isn't a new copy.
    private struct Known {
        let hash: String
        /// It was `lastLocalClip`, which is `previousClip` since the change.
        let wasCurrent: Bool
        let keptUnsent: String?, unreadChangeAt: Date?, unreadCopy: NetworkCenter.LocalCopy?
    }
    /// When the pasteboard changed, until that copy is read. It isn't read while nobody could receive it.
    private var unreadChangeAt: Date?
    /// The same, unless it's too old to deliver. By the clock, because timers stand still while the Mac sleeps.
    private var freshUnreadChange: Date? { unreadChangeAt.flatMap { Date().timeIntervalSince($0) < SynclikoProtocol.latestMaxAge ? $0 : nil } }
    /// Its place in the network's order of copies. Kept for as long as it's the last copy, because a server may ask for it at any time.
    private var unreadCopy: NetworkCenter.LocalCopy?
    /// Hash of the current copy if it went to Recent before any phone got it.
    private var keptUnsent: String?
    /// Devices connected over version 1 that take clips right now. Not those that are here over the network, too: nobody gets anything twice.
    private var receivers: [ConnectedPeer] {
        let here = Set(network.states.filter(\.online).map(\.id))
        return connectedPeers.filter { $0.hello.paused != true && Self.networkId($0).map(here.contains) != true }
    }
    /// The same for the network.
    private var networkReceivers: [DeviceState] { network.states.filter(\.isReceiving) }
    /// Those of the last look, to notice who came since.
    private var knownReceivers: Set<Device.ID> = []
    /// When a phone was last taken off pause. What was copied here before that isn't for it: it may have copied something
    /// newer meanwhile, which we don't hear about.
    private var resumedAt: [Data: Date] = [:]
    private var waitingTimer: Timer?
    /// Ids of clips that already arrived. A phone re-sends a clip whose acknowledgement got lost; applying it
    /// again would overwrite whatever was copied here since.
    private var receivedIds: [String] = []
    /// When each connected phone connected.
    private var connectedSince: [Data: Date] = [:]
    /// Phones being let into the network: they aren't shown twice meanwhile.
    private var admitting: Set<Device.ID> = []
    /// Fingerprints of phones that the user has just paired with the old code, and when. They may come into the network even if they were removed
    /// once, but only in the first two minutes: a removal after the pairing counts.
    private var justPaired: [Data: Date] = [:]
    /// Fingerprints of phones that the user removed, possibly while they were being let in.
    private var removedByUser: Set<PairedDevice.ID> = []
    private var pairingTimer: Timer?
    /// Pairing was asked for before the server was up; show the code as soon as it is.
    private var pairWhenListening = false
    private var undoTimer: Timer?
    private var observers: [NSObjectProtocol] = []
    #if DEBUG
    private var unsentTestFile = DebugFlags.sendFile
    #endif
    /// Debug snapshots (see Snapshot.swift) run on made-up data and never touch the network,
    /// the Keychain or saved settings.
    private(set) var isPreview = false
    /// Fingerprints shown as online in previews (real peers can't be constructed outside the server).
    var previewOnline: Set<String> = []

    init() {
        // First of all: it decides whether the id, the key and the devices are this Mac's own.
        let mac = MacCheck(), deviceStore = DeviceStore(), historyStore = HistoryStore()
        if mac.isAnotherOne {
            LocalDevice.forgetId()
            deviceStore.save([])
            NetworkKeychainStore(service: AppEnvironment.networkKeychainService).delete()
            try? FileManager.default.removeItem(at: AppEnvironment.networkState)
        }
        settings = .standard
        (self.deviceStore, self.historyStore) = (deviceStore, historyStore)
        deviceId = LocalDevice.id
        updates = UpdateChecker()
        quickPaste = QuickPaste()
        files = FileCenter(store: FileStore())
        pasteboard = PasteboardBridge(deviceId: deviceId)
        isPaused = UserDefaults.standard.bool(forKey: "paused")
        historyLimit = UserDefaults.standard.object(forKey: "historyLimit") as? Int ?? 30
        hidesSecrets = UserDefaults.standard.object(forKey: "hidesSecrets") as? Bool ?? true
        paired = deviceStore.load()
        history = historyStore.load()
        start(mac)
        isFromAnotherMac = MacCheck.startedOver && paired.isEmpty
    }

    #if DEBUG
    init(preview devices: [Device], history: [HistoryItem]) {
        (settings, deviceStore, historyStore) = (nil, nil, nil)
        deviceId = "mac-preview"
        updates = UpdateChecker(enabled: false)
        quickPaste = QuickPaste(enabled: false)
        files = FileCenter(store: nil)
        pasteboard = PasteboardBridge(deviceId: deviceId)
        historyLimit = 30
        hidesSecrets = true
        isPreview = true
        self.history = history
        status = .listening(port: SynclikoProtocol.defaultPort)
        pasteboardAccess = .alwaysAllow
        loginItemStatus = .enabled
        setPreview(devices: devices)
    }

    /// For tests: really connects, but on 127.0.0.1 only and with keys of its own, and keeps at most its devices.
    init(testing identity: TLSIdentity, _ paired: [PairedDevice], _ configuration: NetworkNode.Configuration, store: DeviceStore? = nil) {
        (settings, deviceStore, historyStore) = (nil, store, nil)
        deviceId = "mac-test"
        updates = UpdateChecker(enabled: false)
        quickPaste = QuickPaste(enabled: false)
        files = FileCenter(store: nil)
        pasteboard = PasteboardBridge(deviceId: deviceId)
        historyLimit = 30
        hidesSecrets = true
        self.paired = paired
        self.identity = identity
        let hello = Hello(deviceId: deviceId, deviceName: "Test Mac", platform: .macos, appVersion: "0")
        var server = SyncServer.Configuration(identity: identity, hello: hello, preferredPort: 0, files: FileHandling(folder: configuration.received, store: LocalFiles.keep))
        server.bind = configuration.bind
        connect(server, configuration)
    }

    /// The same for the command line's end-to-end tests: everything it writes goes into `folder`, the keys, too, so it can be quit and started again.
    convenience init(testingIn folder: URL) {
        do {
            let keyFile = folder.appending(path: "network.key"), saved = try? Data(contentsOf: keyFile), devices = DeviceStore(folder.appending(path: "devices.json"))
            let key = try saved.flatMap { try NetworkIdentity(exported: $0) } ?? .generate()
            if saved == nil { try key.exported().write(to: keyFile) }
            var network = NetworkNode.Configuration(identity: key, store: NetworkFileStore(folder.appending(path: "network.json")), name: "Test Mac",
                                                    version: LocalDevice.appVersion, received: folder.appending(path: "incoming"))
            (network.port, network.bind, network.discovers) = (0, "127.0.0.1", false)
            self.init(testing: try Self.oldIdentity(in: folder), devices.load(), network, store: devices)
        } catch { fatalError("test: \(error)") }
    }

    private static func oldIdentity(in folder: URL) throws -> TLSIdentity {
        let key = folder.appending(path: "identity.key"), certificate = folder.appending(path: "identity.der")
        if let key = try? Data(contentsOf: key), let certificate = try? Data(contentsOf: certificate) {
            return TLSIdentity(privateKey: try .init(rawRepresentation: key), certificateDER: certificate)
        }
        let identity = try TLSIdentity.generate(commonName: "Test Mac")
        try identity.privateKey.rawRepresentation.write(to: key)
        try identity.certificateDER.write(to: certificate)
        return identity
    }

    func setPreview(devices: [Device]? = nil, history: [HistoryItem]? = nil, pairing: PairingSession?? = nil,
                    candidate: PairingCandidate?? = nil, outcome: PairingOutcome?? = nil, access: NSPasteboard.AccessBehavior? = nil,
                    removed: [HistoryItem]? = nil, waiting: Bool? = nil, fromAnotherMac: Bool? = nil) {
        if let devices { network.setPreview(devices.map { DeviceState(device: $0, online: false, isOff: false) }) }
        if let history { self.history = history }
        if let pairing { self.pairing = pairing }
        if let candidate { pendingPairing = candidate }
        if let outcome { pairingOutcome = outcome }
        if let access { pasteboardAccess = access }
        if let removed { (removedClips, undoLimit) = (removed, nil) }
        if let waiting { waitingForPhone = waiting }
        if let fromAnotherMac { isFromAnotherMac = fromAnotherMac }
    }

    /// Lets a preview notice copies on the snapshots' pasteboard.
    func setPreviewWatching(_ on: Bool) {
        pasteboard.onChange = { [weak self] in self?.pasteboardChanged(mayBeBack: $0) }
        if on { watchPasteboardIfNeeded() } else { pasteboard.stop() }
    }
    #endif

    /// All devices with their live state, connected ones first.
    var deviceStates: [DeviceState] {
        let old = paired.map { device in
            let peer = connectedPeers.first { $0.fingerprint.hexString == device.fingerprintHex }
            return DeviceState(device: Device(device), online: peer != nil, route: peer.map { $0.isTailscale ? .tailscale : .wifi }, paused: peer?.hello.paused == true)
        }
        // On its way to the network, a phone is known in both.
        let half = admitting.union(paired.compactMap(\.netKey))
        var states = old + network.states.filter { !half.contains($0.id) }
        for index in states.indices where previewOnline.contains(states[index].id) { (states[index].online, states[index].route) = (true, .wifi) }
        return states.filter(\.online) + states.filter { !$0.online }
    }

    var devices: [Device] { deviceStates.map(\.device) }

    /// The state in a word or two, for the menu header: the device rows below it carry the names.
    var headline: String {
        guard !isPaused, case .listening = status else { return statusLine }
        if devices.isEmpty { return String(localized: "No devices yet") }
        return isConnected ? String(localized: "Connected") : String(localized: "No connection")
    }

    var statusLine: String {
        if isPaused { return String(localized: "Sync is paused") }
        let online = deviceStates.filter(\.online)
        if let first = online.first {
            return online.count == 1
                ? String(localized: "Connected to \(first.device.name)")
                : String(localized: "Connected to \(online.count) devices")
        }
        switch status {
        case .starting: return String(localized: "Starting…")
        case .failed: return String(localized: "Can’t accept connections")
        case .listening:
            // Phones close the connection while their screen is off; each device row says so.
            return devices.isEmpty ? String(localized: "No devices yet") : String(localized: "No connection")
        }
    }

    var isConnected: Bool { deviceStates.contains(where: \.online) }

    /// Why devices can't connect, in words for the user.
    var connectionProblem: String? { startupError ?? network.failure }

    // MARK: Lifecycle

    private func start(_ mac: MacCheck) {
        do {
            let store = KeychainIdentityStore(service: AppEnvironment.keychainService), name = "Syncliko \(deviceName)"
            if mac.isAnotherOne { try store.save(.generate(commonName: name)) }
            identity = try store.loadOrCreate(commonName: name)
            // Only now: if anything above fails, the next launch starts over again.
            mac.remember()
        } catch {
            startupError = String(localized: "Syncliko couldn’t read its encryption key from the Keychain. Allow access when macOS asks, then restart Syncliko.")
            status = .failed("identity")
            log.error("identity: \(String(describing: error), privacy: .public)")
            return
        }
        guard let identity else { return }
        let hello = Hello(deviceId: deviceId, deviceName: deviceName, platform: .macos, appVersion: LocalDevice.appVersion, paused: isPaused ? true : nil)
        let savedPort = UInt16(clamping: UserDefaults.standard.integer(forKey: "port"))
        connect(.init(
            identity: identity,
            hello: hello,
            preferredPort: savedPort == 0 ? AppEnvironment.defaultPort : savedPort,
            fallbackPort: UInt16(clamping: UserDefaults.standard.integer(forKey: "fallbackPort")),
            bonjourName: AppEnvironment.isUnderTest ? nil : deviceName,
            files: FileHandling(folder: LocalFiles.temporaryFolder, store: LocalFiles.keep)
        ), networkConfiguration())
    }

    /// Nil if its key can't be read. Phones with 0.5 and older connect all the same.
    private func networkConfiguration() -> NetworkNode.Configuration? {
        do {
            let key = try NetworkKeychainStore(service: AppEnvironment.networkKeychainService).loadOrCreate()
            var configuration = NetworkNode.Configuration(identity: key, store: NetworkFileStore(AppEnvironment.networkState), name: deviceName,
                                                          version: LocalDevice.appVersion, received: LocalFiles.temporaryFolder)
            configuration.port = AppEnvironment.networkPort
            configuration.discovers = !AppEnvironment.isUnderTest
            return configuration
        } catch {
            network.fail(String(localized: "Syncliko couldn’t read its encryption key from the Keychain. Allow access when macOS asks, then restart Syncliko."))
            log.error("network identity: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private func connect(_ configuration: SyncServer.Configuration, _ networkConfiguration: NetworkNode.Configuration?) {
        let server = SyncServer(configuration: configuration) { [weak self] event in
            // Hop to the main thread preserving event order.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
        }
        self.server = server
        NetworkInterfaces.refreshTailscaleName { [weak server] in server?.refreshEndpoints() }
        server.start(trustedFingerprints: trustedFingerprints) { port in NetworkInterfaces.endpoints(port: port) }

        network.expected = { [weak self] in Set(self?.paired.compactMap(\.netKey) ?? []) }
        network.onChange = { [weak self] in self?.networkChanged(missing: $0) }
        network.onClip = { [weak self] in self?.received($0, fromNetwork: $1, apply: $2) }
        network.onOutcome = { [weak self] in self?.pairingEnded($0) }
        // Whoever pairs from the terminal compares the digits there.
        network.onCompare = { [weak self] in if !LocalAPI.shared.isPairing { self?.presentPairingWindow?() } }
        network.onFile = { [weak self] transfer in
            guard let self, let device = devices.first(where: { $0.id == transfer.peer.description }) else { return }
            files.changed(transfer, with: device)
        }
        if var networkConfiguration {
            networkConfiguration.keep = LocalFiles.keep
            network.start(networkConfiguration, isPaused: isPaused)
        }

        files.onSend = { [weak self] file, device in
            if let fingerprint = self?.fingerprint(device) { self?.server?.sendFile(file, to: fingerprint) } else { self?.network.sendFile(file, to: device) }
        }
        files.onCancel = { [weak self] id, device in
            if let fingerprint = self?.fingerprint(device) { self?.server?.cancelFile(id, with: fingerprint) } else { self?.network.cancelFile(id) }
        }
        files.onAccept = { [weak self] in self?.network.allowFile($0) }
        network.onAllowed = { [weak self] in self?.give($0) }
        network.setAlongside(alongside)
        pasteboard.onChange = { [weak self] in self?.pasteboardChanged(mayBeBack: $0) }
        watchPasteboardIfNeeded()
        refreshPasteboardAccess()

        pathMonitor.pathUpdateHandler = { [weak self, weak server] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.network.networkChanged() } }
            let server = server
            NetworkInterfaces.refreshTailscaleName { server?.refreshEndpoints() }
            server?.restartIfNeeded()
            server?.refreshEndpoints()
        }
        pathMonitor.start(queue: .global(qos: .utility))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            // macOS waits until this returns.
            MainActor.assumeIsolated { self?.network.sleep() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.freshUnreadChange == nil { self.forgetWaitingCopy() }
                self.server?.restartIfNeeded()
                self.server?.refreshEndpoints()
                self.network.wake()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.server?.stop()
                self?.network.stop()
                self?.files.stopZipping()
                HistoryStore.flush()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshPasteboardAccess()
                self?.loginItemStatus = SMAppService.mainApp.status
            }
        })
    }

    /// Polls the pasteboard only when a copy could go somewhere: no timer wakes the Mac while syncing is
    /// paused or nothing is paired.
    private func watchPasteboardIfNeeded() {
        guard isPaused || devices.isEmpty else { return pasteboard.start() }
        guard pasteboard.isWatching else { return }
        pasteboard.stop()
        // What gets copied from here on goes unnoticed. So nothing from before may be sent later: by then it could be
        // the wrong content, or something copied during a pause on purpose.
        forgetWaitingCopy()
        lastLocalClip = nil
        previousClip = nil
        keptUnsent = nil
        unreadCopy = nil
        // For the network: what is on the clipboard from now on is newer than all it knows, whatever it is.
        _ = network.copied()
    }

    private var trustedFingerprints: Set<Data> { Set(paired.compactMap { Data(hexString: $0.fingerprintHex) }) }

    /// Nil for a device that isn't connected over version 1.
    private func fingerprint(_ id: Device.ID) -> Data? { paired.contains { $0.id == id } ? Data(hexString: id) : nil }

    func refreshPasteboardAccess() {
        pasteboardAccess = pasteboard.accessBehavior
        loginItemStatus = SMAppService.mainApp.status
    }

    /// First launch with nothing paired: show the pairing window right away (menu bar apps have no window).
    func showWelcomeIfNeeded() {
        guard !isPreview, !AppDelegate.isCalledByCommand, devices.isEmpty, !UserDefaults.standard.bool(forKey: "welcomed") else { return }
        UserDefaults.standard.set(true, forKey: "welcomed")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            self.beginPairing()
            self.presentPairingWindow?()
        }
    }

    // MARK: Clipboard flow

    /// The pasteboard changed. We read it only when someone can receive it or Recent keeps every copy — fewer reads
    /// means fewer privacy prompts and no needless exposure of what the user copies.
    private func pasteboardChanged(mayBeBack: Bool) {
        refreshPasteboardAccess()
        // Whatever is there now, readable or not, replaces the clip a reconnecting phone would have got.
        if let clip = lastLocalClip { previousClip = (clip, lastLocalAt, lastLocalDelivered) }
        let hash = mayBeBack ? lastLocalClip?.header.sha256 ?? keptUnsent : nil
        let known = hash.map { Known(hash: $0, wasCurrent: lastLocalClip != nil, keptUnsent: keptUnsent, unreadChangeAt: unreadChangeAt, unreadCopy: unreadCopy) }
        lastLocalClip = nil
        keptUnsent = nil
        guard !isPaused, pasteboardAccess != .alwaysDeny else { return }
        unreadChangeAt = Date()
        unreadCopy = network.copied()
        guard receivers.isEmpty, networkReceivers.isEmpty else { return readAndSend(known: known) }
        waitForPhone()
        if keepsLocalCopies { keepUnsentCopy(known) }
    }

    /// Puts a copy that no phone can take right now in Recent. It may still be sent later (see waitForPhone).
    private func keepUnsentCopy(_ known: Known?) {
        let copiedAt = Date(), copy = unreadCopy
        pasteboard.read { [weak self] clip, isCurrent in
            guard let self, let clip else { return }
            if let known, known.hash == clip.header.sha256 {
                // Unless a device has come and got it meanwhile.
                if isCurrent, let copy, unreadCopy === copy { goBack(to: known, from: copy) }
                return
            }
            guard keepsLocalCopies, !echo.shouldSuppress(clip.header.sha256) else { return }
            if isCurrent { keptUnsent = clip.header.sha256 }
            remember(HistoryItem(clip: clip, direction: .sent, peerName: nil, date: copiedAt))
        }
    }

    /// Nothing was copied: what was there before is back.
    private func goBack(to known: Known, from copy: NetworkCenter.LocalCopy) {
        network.takeBack(copy)
        if known.wasCurrent, let previousClip { (lastLocalClip, lastLocalAt, lastLocalDelivered) = previousClip }
        keptUnsent = known.keptUnsent
        // It may still wait for a phone. The timer started anew, but what counts is the time.
        if known.unreadChangeAt == nil { forgetWaitingCopy() } else { unreadChangeAt = known.unreadChangeAt }
        unreadCopy = known.unreadCopy
    }

    /// Keeps the unread copy for as long as it's worth delivering.
    private func waitForPhone() {
        // A paused phone says so in its own row, and servers don't get it anyway.
        waitingForPhone = !deviceStates.contains { $0.online && $0.device.kind != .server }
        waitingTimer?.invalidate()
        waitingTimer = Timer.scheduledTimer(withTimeInterval: SynclikoProtocol.latestMaxAge, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetWaitingCopy() }
        }
    }

    private func deliverWaitingCopy(to peer: ConnectedPeer) {
        guard let unreadChangeAt, !isPaused, peer.hello.paused != true,
              unreadChangeAt > resumedAt[peer.fingerprint, default: .distantPast] else { return }
        if freshUnreadChange == nil { forgetWaitingCopy() } else { readAndSend(to: .phone(peer)) }
    }

    private func forgetWaitingCopy() {
        unreadChangeAt = nil
        waitingForPhone = false
        waitingTimer?.invalidate()
        waitingTimer = nil
    }

    private enum Audience {
        case everyone
        /// A waiting copy goes to the device that has just come. The network looks after its own latecomers itself, once it has the content.
        case phone(ConnectedPeer)
        case network
    }

    private func readAndSend(to audience: Audience = .everyone, known: Known? = nil) {
        let copiedAt = unreadChangeAt ?? Date(), copy = unreadCopy ?? network.copied()
        pasteboard.read { [weak self] clip, isCurrent in
            guard let self else { return }
            // One that was still to be sent goes out like any other.
            if let clip, let known, known.hash == clip.header.sha256, known.unreadChangeAt == nil {
                if isCurrent, !isPaused { goBack(to: known, from: copy) }
                return
            }
            guard isCurrent else {
                // Converting a big image can take seconds, and something newer arrived meanwhile. Sending this now would
                // put the older content on the phone, but it was copied, so it belongs in Recent.
                if let clip, !isPaused { remember(HistoryItem(clip: clip, direction: .sent, peerName: nil, date: copiedAt)) }
                return
            }
            // Read (or unreadable: a folder, say). Either way nothing is waiting any more.
            forgetWaitingCopy()
            unreadCopy = nil
            guard var clip, !isPaused else { return }
            var phones: [ConnectedPeer] = []
            switch audience {
            case .everyone:
                if echo.shouldSuppress(clip.header.sha256) {
                    network.takeBack(copy)
                    // The same content again: a phone that missed it can still get the first copy.
                    if let previousClip, previousClip.clip.header.sha256 == clip.header.sha256 {
                        (lastLocalClip, lastLocalAt, lastLocalDelivered) = previousClip
                    }
                    return
                }
                phones = receivers
            // That phone hasn't seen this copy; another one may have got it a moment ago.
            case .phone(let peer): phones = receivers.filter { $0.fingerprint == peer.fingerprint }
            case .network: break
            }
            clip.header.createdAt = Int64(copiedAt.timeIntervalSince1970 * 1000)
            echo.note(clip.header.sha256)
            noteCurrent(clip)
            for phone in phones { server?.send(clip, to: phone.fingerprint) }
            let sent = clip, names = phones.map(\.hello.deviceName) + networkReceivers.map(\.device.name)
            Task { await network.send(sent, as: copy) }
            log.notice("sent \(clip.kind.rawValue, privacy: .public) \(clip.content.count) B to \(names.count)")
            pulse(.sent)
            // Not if it was in Recent already and the user removed it before the phone came.
            if keptUnsent == clip.header.sha256, !history.contains(where: { $0.clip.header.sha256 == keptUnsent }) { return }
            remember(clip, .sent, peer: names.isEmpty ? nil : names.formatted())
        }
    }

    /// From a phone with 0.5 or older.
    private func received(_ clip: Clip, from peer: ConnectedPeer) {
        let isOlder = isOlderThanOurs(clip, from: peer)
        guard received(clip, from: peer.hello.deviceName, isOlder: isOlder, except: peer) else { return }
        // On to the network. What the phone brings along may be a minute old already; later, only the clocks could say so, and those are off.
        let copy = network.copied(ago: hasJustConnected(peer, with: clip) ? min(max(0, Date().timeIntervalSince(clip.createdAt)), 60) : 0)
        Task { await network.send(clip, as: copy, except: Self.networkId(peer)) }
    }

    /// From the network, which has passed it on to its own members already.
    private func received(_ clip: Clip, fromNetwork name: String, apply: Bool) {
        _ = received(clip, from: name, isOlder: !apply)
    }

    /// Returns whether it's on the clipboard now, and with the phones connected over version 1.
    private func received(_ clip: Clip, from name: String, isOlder: Bool, except sender: ConnectedPeer? = nil) -> Bool {
        log.notice("received \(clip.kind.rawValue, privacy: .public) \(clip.content.count) B from \(name, privacy: .public)")
        // Our own copy coming back would overwrite whatever was copied here since.
        guard !isPaused, clip.header.origin != deviceId, !receivedIds.contains(clip.id) else { return false }
        receivedIds = receivedIds.suffix(31) + [clip.id]
        LocalAPI.shared.tell(clip, from: name, apply: !isOlder)
        // Two Macs of this network got it from the same phone, and each passed it on. It's here already, and went to the others from here.
        if !isOlder, lastLocalClip?.header.sha256 == clip.header.sha256, echo.shouldSuppress(clip.header.sha256) {
            if let sender { lastLocalDelivered.insert(sender.fingerprint) }
            return false
        }
        if isOlder {
            // Both sides copied something while apart. The newer copy wins on both; this one only goes to Recent.
            pulse(.received)
            remember(clip, .received, peer: name)
            return false
        }
        echo.note(clip.header.sha256)
        noteCurrent(clip)
        forgetWaitingCopy()
        unreadCopy = nil
        pasteboard.write(clip)
        // Forward to other connected devices (phone → Mac → tablet).
        for other in receivers where other.fingerprint != sender?.fingerprint { server?.send(clip, to: other.fingerprint) }
        pulse(.received)
        remember(clip, .received, peer: name)
        return true
    }

    /// A copy that comes from the command line instead of the clipboard: it goes on the clipboard here and to all devices, or with `only` just to
    /// these. Returns to how many it went.
    func copy(_ clip: Clip, only: Set<Device.ID> = []) async -> Int {
        var place: NetworkCenter.LocalCopy?
        if only.isEmpty {
            forgetWaitingCopy()
            unreadCopy = nil
            echo.note(clip.header.sha256)
            pasteboard.write(clip)
            place = network.copied()
            // As with anything else copied during a pause, nobody gets it later either.
            if isPaused { (lastLocalClip, previousClip) = (nil, nil) } else { noteCurrent(clip) }
        }
        if isPaused { return 0 }
        let phones = receivers.filter { only.isEmpty || only.contains($0.id) }
        for phone in phones { server?.send(clip, to: phone.fingerprint) }
        let members = only.isEmpty ? networkReceivers : network.states.filter { only.contains($0.id) && $0.online && !$0.paused && $0.isOff != true }
        let names = phones.map(\.hello.deviceName) + members.map(\.device.name)
        if only.isEmpty || !names.isEmpty {
            pulse(.sent)
            remember(clip, .sent, peer: names.isEmpty ? nil : names.formatted())
        }
        let count = if let place { await network.send(clip, as: place) } else { await network.send(clip, only: Array(only)) }
        return phones.count + count
    }

    /// What is on the clipboard now and which device it's from, for the command line. Nil if it's nothing that Syncliko syncs.
    func currentCopy() async -> (clip: Clip, from: String)? {
        // Something may have been copied within the last half second.
        pasteboard.checkNow()
        let read = await withCheckedContinuation { continuation in pasteboard.read(evenOurs: true) { clip, _ in continuation.resume(returning: clip) } }
        // Without access to the clipboard there is still what came from the others.
        guard var clip = read ?? lastLocalClip else { return nil }
        let known = history.first { $0.clip.header.sha256 == clip.header.sha256 }
        if let known { (clip.header.id, clip.header.createdAt) = (known.id, known.clip.header.createdAt) }
        return (clip, known?.direction == .received ? known?.peerName ?? deviceName : deviceName)
    }

    /// What a server would get is marked as a secret.
    var isLastCopySecret: Bool { unreadCopy == nil ? lastLocalClip?.header.sensitive == true : pasteboard.isSecret }

    /// A server may have what was copied last. That may not have been read yet, if nobody else could get it.
    func give(_ request: NetworkCenter.ClipRequest, minutes: Int = 0) {
        guard let copy = unreadCopy else { return network.give(request.id, minutes: minutes) }
        pasteboard.read { [weak self] clip, isCurrent in
            guard let self else { return }
            if let clip, isCurrent {
                forgetWaitingCopy()
                unreadCopy = nil
                noteCurrent(clip)
            }
            Task { [network] in
                if let clip, isCurrent { await network.send(clip, as: copy) }
                network.give(request.id, minutes: minutes)
            }
        }
    }

    /// Puts what a server copied on the clipboard, from where it goes on like any other copy.
    func take(_ offer: NetworkCenter.Offer) {
        echo.reset()
        pasteboard.restore(offer.clip)
        network.dismissOffer(offer.id)
    }

    /// Whether a clip a phone brings along right after reconnecting was copied before the one we got meanwhile, here or
    /// from another device. Only then: the clocks of two devices are good enough to order copies minutes apart, not seconds.
    private func isOlderThanOurs(_ clip: Clip, from peer: ConnectedPeer) -> Bool {
        guard hasJustConnected(peer, with: clip) else { return false }
        if let change = freshUnreadChange { return clip.createdAt < change }
        guard let ours = lastLocalClip, ours.header.origin != peer.hello.deviceId else { return false }
        // The phone has ours already, so what it sends now was copied after that, whatever its clock says. (A big clip
        // may have been on its way since before.)
        if lastLocalDelivered.contains(peer.fingerprint), clip.content.count <= SynclikoProtocol.chunkSize { return false }
        return clip.createdAt < ours.createdAt
    }

    private func hasJustConnected(_ peer: ConnectedPeer, with clip: Clip) -> Bool {
        // Big clips arrive later than they were offered: allow for a slow link (100 KB/s).
        let window = 5 + Double(clip.content.count) / 100_000
        return connectedSince[peer.fingerprint].map { Date().timeIntervalSince($0) < window } ?? false
    }

    private func noteCurrent(_ clip: Clip) {
        lastLocalClip = clip
        lastLocalAt = Date()
        lastLocalDelivered = []
    }

    // MARK: Recent

    private func pulse(_ direction: HistoryItem.Direction) {
        lastActivity = direction
        activityPulse += 1
    }

    private func remember(_ clip: Clip, _ direction: HistoryItem.Direction, peer: String?) {
        remember(HistoryItem(clip: clip, direction: direction, peerName: peer, date: Date()))
    }

    /// Adds an item in its place by date; one with the same content gives way to it (but stays pinned).
    private func remember(_ item: HistoryItem) {
        var item = item
        let same = history.filter { $0.clip.header.sha256 == item.clip.header.sha256 }
        item.pinned = same.contains(where: \.pinned)
        guard historyLimit > 0 || item.pinned, !same.contains(where: { $0.date > item.date }) else { return }
        let rest = history.filter { $0.clip.header.sha256 != item.clip.header.sha256 }
        setHistory(trimmed(([item] + rest).sorted { $0.date > $1.date }))
    }

    private func trimmed(_ items: [HistoryItem]) -> [HistoryItem] {
        var room = historyLimit
        return items.filter { item in
            if item.pinned { return true }
            room -= 1
            return room >= 0
        }
    }

    private func setHistory(_ items: [HistoryItem]) {
        history = items
        guard !isPreview else { return }
        historyStore?.save(items) { [weak self] mapped in
            guard let self else { return }
            // Same bytes, now backed by the file instead of memory.
            for index in history.indices {
                if let content = mapped[history[index].id] { history[index].clip.content = content }
            }
            if let clip = lastLocalClip, let content = mapped[clip.id] { lastLocalClip?.content = content }
        }
    }

    /// Puts a clip back on the pasteboard, as if it was just copied here.
    func restore(_ item: HistoryItem) {
        echo.reset()
        pasteboard.restore(item.clip)
    }

    func togglePin(_ item: HistoryItem) {
        guard let index = history.firstIndex(where: { $0.id == item.id }) else { return }
        var items = history
        items[index].pinned.toggle()
        setHistory(trimmed(items))
        // Unpinned past the limit, it's gone at once. That can be undone like any other removal.
        if !history.contains(where: { $0.id == item.id }) { offerUndo([item]) }
    }

    func delete(_ item: HistoryItem) { remove { $0.id == item.id } }

    /// Clears Recent; pinned clips stay.
    func clearHistory() { remove { !$0.pinned } }

    private func remove(_ shouldRemove: (HistoryItem) -> Bool) {
        let removed = history.filter(shouldRemove)
        guard !removed.isEmpty else { return }
        setHistory(history.filter { !shouldRemove($0) })
        offerUndo(removed)
    }

    /// One after the other adds up: Undo brings back all of them.
    private func offerUndo(_ removed: [HistoryItem], limit: Int? = nil) {
        removedClips += removed
        undoLimit = undoLimit ?? limit
        undoTimer?.invalidate()
        undoTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.removedClips = []
                self?.undoLimit = nil
            }
        }
    }

    func undoRemoval() {
        if let undoLimit { historyLimit = max(historyLimit, undoLimit) } // drops nothing, so removedClips stays as it is
        undoLimit = nil
        var items = history
        for removed in removedClips.sorted(by: { $0.date > $1.date }) {
            // The same thing may have been copied again since; it keeps the pin then.
            if let index = items.firstIndex(where: { $0.clip.header.sha256 == removed.clip.header.sha256 }) {
                items[index].pinned = items[index].pinned || removed.pinned
            } else {
                items.append(removed)
            }
        }
        items.sort { $0.date > $1.date }
        undoTimer?.invalidate()
        removedClips = []
        setHistory(trimmed(items))
    }

    /// Opens a link in the browser, an image in its default app.
    func open(_ item: HistoryItem) {
        if let link = item.link {
            NSWorkspace.shared.open(link)
        } else if item.clip.kind == .image {
            let ext = UTType(mimeType: item.clip.header.mime)?.preferredFilenameExtension ?? "png"
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("Syncliko \(item.id.prefix(8)).\(ext)")
            do {
                try item.clip.content.write(to: file, options: .atomic)
                NSWorkspace.shared.open(file)
            } catch {
                log.error("open image: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: Server events

    private func handle(_ event: SyncServer.Event) {
        switch event {
        case .listening(let port):
            status = .listening(port: port)
            // Phones know this Mac by its port, so it has to stay the same. A port taken because another program (or a
            // second copy of Syncliko) held the usual one is remembered separately and doesn't replace it.
            if port != server?.configuration.preferredPort { settings?.set(Int(port), forKey: "fallbackPort") }
            log.notice("listening on port \(port, privacy: .public)")
            if pairWhenListening || (DebugFlags.autoPair && pairing == nil) { DebugFlags.oldCode || pairWhenListening ? beginOldPairing() : beginPairing() }
        case .listenerFailed(let message):
            status = .failed(message)
            log.error("listener: \(message, privacy: .public)")
        case .peerConnected(let peer):
            log.notice("connected: \(peer.hello.deviceName, privacy: .public) @ \(peer.address, privacy: .public)")
            connectedPeers.removeAll { $0.fingerprint == peer.fingerprint }
            connectedPeers.append(peer)
            connectedSince[peer.fingerprint] = Date()
            updateDevice(peer)
            bringOver(peer)
            // Deliver a copy made while the phone was away, like Universal Clipboard does.
            deliverWaitingCopy(to: peer)
            LocalAPI.shared.tell(.changed)
            #if DEBUG
            sendTestFile()
            #endif
        case .peerUpdated(let peer):
            guard let index = connectedPeers.firstIndex(where: { $0.fingerprint == peer.fingerprint }) else { break }
            if connectedPeers[index].hello.paused == true, peer.hello.paused != true { resumedAt[peer.fingerprint] = Date() }
            connectedPeers[index] = peer
            updateDevice(peer)
            bringOver(peer)
            LocalAPI.shared.tell(.changed)
        case .peerDisconnected(let fingerprint):
            if let peer = connectedPeers.first(where: { $0.fingerprint == fingerprint }) { updateDevice(peer) }
            connectedPeers.removeAll { $0.fingerprint == fingerprint }
            connectedSince[fingerprint] = nil
            LocalAPI.shared.tell(.changed)
        case .clipDelivered(let id, let fingerprint):
            if let device = paired.first(where: { $0.fingerprintHex == fingerprint.hexString }) { LocalAPI.shared.tell(.delivered(id: id, to: device.name)) }
            if lastLocalClip?.id == id { lastLocalDelivered.insert(fingerprint) }
            if previousClip?.clip.id == id { previousClip?.delivered.insert(fingerprint) }
        case .clipReceived(let clip, let peer):
            received(clip, from: peer)
        case .file(let transfer, let fingerprint):
            if let device = paired.first(where: { $0.fingerprintHex == fingerprint.hexString }) { files.changed(transfer, with: Device(device)) }
        case .requestLatest(let peer):
            // Phones ask after every reconnect. Not while a newer copy is about to be read (see peerConnected), and
            // never a clip the phone made or already got: that would overwrite whatever was copied on it since.
            if receivers.contains(where: { $0.fingerprint == peer.fingerprint }), !isPaused, freshUnreadChange == nil,
               let clip = lastLocalClip, clip.header.origin != peer.hello.deviceId,
               !lastLocalDelivered.contains(peer.fingerprint),
               lastLocalAt > resumedAt[peer.fingerprint, default: .distantPast],
               Date().timeIntervalSince(lastLocalAt) < SynclikoProtocol.latestMaxAge {
                server?.send(clip, to: peer.fingerprint)
            }
        case .pairingRequested(let candidate):
            pendingPairing = candidate
            log.notice("pairing requested by \(candidate.request.deviceName, privacy: .public)")
            if DebugFlags.autoAcceptPairing {
                resolvePairing(accept: true)
            } else {
                presentPairingWindow?()
            }
        case .pairingFinished(let device, let candidateID, _):
            let wasPending = candidateID != nil && pendingPairing?.id == candidateID
            if wasPending {
                pendingPairing = nil
                isConfirmingPairing = false
            }
            if let device {
                paired.removeAll { $0.fingerprintHex == device.fingerprintHex || $0.deviceId == device.deviceId }
                paired.append(device)
                deviceStore?.save(paired)
                Data(hexString: device.fingerprintHex).map { justPaired[$0] = Date() }
                removedByUser.remove(device.id)
                devicesChanged()
                pairingEnded(.paired(device.name))
            } else if wasPending {
                // The code is single-use, so the one on screen is dead: say what happened and offer a new one.
                pairingOutcome = .failed
                endPairing()
            }
        }
    }

    /// Remembers a connected device's current name and that it was here just now.
    private func updateDevice(_ peer: ConnectedPeer) {
        guard let index = paired.firstIndex(where: { $0.fingerprintHex == peer.fingerprint.hexString }) else { return }
        paired[index].name = peer.hello.deviceName
        paired[index].lastSeen = Date()
        deviceStore?.save(paired)
    }

    // MARK: From version 1 to the network

    /// The phone's key in the network, if its version has one.
    private static func networkKey(_ peer: ConnectedPeer) -> Data? { peer.hello.netKey.flatMap { Data(base64URLEncoded: $0) } }
    private static func networkId(_ peer: ConnectedPeer) -> Device.ID? { networkKey(peer).map { DeviceKey(spki: $0).description } }

    /// A phone paired with an older Syncliko says its key in the network: it's let in there without a new pairing, because this connection proves
    /// who it is. It then hears how to find this Mac there. Until it has come that way, everything goes on over this connection.
    private func bringOver(_ peer: ConnectedPeer) {
        let fingerprint = peer.fingerprint.hexString
        guard let key = Self.networkKey(peer), let id = Self.networkId(peer), paired.contains(where: { $0.id == fingerprint }) else { return }
        // Not before it has said its key, which may take it a second hello.
        let isPairedNow = justPaired.removeValue(forKey: peer.fingerprint).map { Date().timeIntervalSince($0) < 120 } ?? false
        admitting.insert(id)
        Task {
            let answer = await network.admit(key, name: peer.hello.deviceName, os: peer.hello.platform.rawValue, again: isPairedNow)
            admitting.remove(id)
            let index = paired.firstIndex { $0.id == fingerprint }
            switch (answer, index) {
            case (.success(let info), let index?):
                paired[index].netKey = id
                deviceStore?.save(paired)
                server?.setNetwork(info, for: peer.fingerprint)
                // It may be here over the network already, because it was added with the new code, too.
                networkChanged(missing: [])
            case (.success, nil):
                // Either the user removed it in the meantime, or it has come over already and this was only another hello.
                if removedByUser.contains(fingerprint) { _ = await network.remove([id]) }
            // Somebody removed it from the network, where this Mac may have been away or paired with it separately. Removed is removed, here, too.
            case (.failure(.wasRemoved), _?): dropRemoved(fingerprint)
            // It can stay as it is.
            case (.failure(let why), _): log.error("network: can't let \(peer.hello.deviceName, privacy: .public) in: \(String(describing: why), privacy: .public)")
            case (nil, _): break
            }
        }
    }

    /// `missing` came over or were on their way, and aren't in the network any more: another device removed them.
    private func networkChanged(missing: Set<Device.ID>) {
        for device in paired {
            guard let id = device.netKey else { continue }
            if let state = network.states.first(where: { $0.id == id }), state.online { cameOver(device, state.device) } else if missing.contains(id) {
                // If it was this Mac that left or was removed, nobody has removed the phone.
                if network.isMember { dropRemoved(device.id) } else {
                    forget(device.id)
                    server?.setTrusted(trustedFingerprints)
                }
            }
        }
        devicesChanged()
        let receivers = Set(networkReceivers.map(\.id))
        defer { knownReceivers = receivers }
        // Deliver a copy made while the device was away.
        if !receivers.isSubset(of: knownReceivers), !isPaused, freshUnreadChange != nil { readAndSend(to: .network) }
        #if DEBUG
        sendTestFile()
        #endif
    }

    /// The phone is here over the network for the first time, so its old pairing is over. One that stayed would be a back door for a phone that
    /// is removed later.
    private func cameOver(_ old: PairedDevice, _ device: Device) {
        log.notice("\(device.name, privacy: .public) came over to the network")
        forget(old.id)
        Data(hexString: old.id).map { server?.release($0) }
        files.move(old.id, to: device)
    }

    private func dropRemoved(_ id: PairedDevice.ID) {
        guard let device = paired.first(where: { $0.id == id }) else { return }
        forget(id)
        server?.setTrusted(trustedFingerprints)
        network.notice = .init(title: String(localized: "\(device.name) was removed from your devices"),
                               message: String(localized: "So it doesn’t get anything from this Mac either. If that was a mistake, add it again."))
        devicesChanged()
    }

    private func forget(_ id: PairedDevice.ID) {
        paired.removeAll { $0.id == id }
        connectedPeers.removeAll { $0.id == id }
        deviceStore?.save(paired)
    }

    #if DEBUG
    private func sendTestFile() {
        guard let path = unsentTestFile, let device = deviceStates.first(where: \.online)?.device else { return }
        unsentTestFile = nil
        files.send([URL(fileURLWithPath: path)], to: device)
    }
    #endif

    // MARK: Pairing

    /// The digits are on the screen, or were until the user said yes. This goes on without the window, too.
    var isComparing: Bool {
        switch network.pairing {
        case .compare, .confirming: true
        default: pendingPairing != nil
        }
    }

    /// Whether another device is involved already.
    var isPairingUnderWay: Bool { pendingPairing != nil || network.pairing?.isUnderWay == true }

    /// Shows a code that phones and computers with 0.6 and newer take.
    func beginPairing() {
        guard !isPairingUnderWay else { return }
        guard network.failure == nil, server != nil else { return beginOldPairing() }
        closePairingWindowState()
        server?.closePairingWindow()
        pairingOutcome = nil
        network.showCode()
    }

    /// Pairing over the network can't work, and why.
    var pairingProblem: String? { server == nil ? startupError : network.failure }

    func pairNearby() {
        guard !isPairingUnderWay else { return }
        endPairing()
        pairingOutcome = nil
        network.showNearby()
    }

    /// With an invite that another device shows, or with a computer nearby.
    func join(_ whom: NetworkNode.Joining) {
        server?.closePairingWindow()
        closePairingWindowState()
        pairingOutcome = nil
        network.join(whom)
    }

    /// Shows the code for phones with 0.5 and older.
    func beginOldPairing() {
        // A phone is waiting for an answer; a new code would leave its request hanging.
        guard !isPairingUnderWay else { return }
        network.endPairing()
        guard let server, let identity, case .listening(let port) = status else {
            pairWhenListening = server != nil
            pairingOutcome = .unavailable
            closePairingWindowState()
            return
        }
        pairWhenListening = false
        pairingOutcome = nil
        let duration: TimeInterval = 300
        let token = server.openPairingWindow(duration: duration)
        let hosts = NetworkInterfaces.endpoints(port: port).map(\.host)
        let invite = PairingInvite(deviceId: deviceId, deviceName: deviceName, fingerprint: identity.fingerprint, token: token, port: Int(port), hosts: hosts)
        pairing = PairingSession(invite: invite, expiresAt: Date().addingTimeInterval(duration))
        #if DEBUG
        log.notice("pairing invite \(invite.url.absoluteString, privacy: .public)")
        if let folder = AppEnvironment.testFolder { try? Data(invite.url.absoluteString.utf8).write(to: folder.appending(path: "old-code"), options: .atomic) }
        #endif
        pairingTimer?.invalidate()
        pairingTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.endPairing() }
        }
    }

    func endPairing() {
        pairWhenListening = false
        server?.closePairingWindow()
        closePairingWindowState()
        if network.pairing != nil { LocalAPI.shared.tell(PairingOutcome.declined) }
        network.endPairing()
    }

    /// Nil: the code has expired.
    private func pairingEnded(_ outcome: PairingOutcome?) {
        pairingOutcome = outcome
        LocalAPI.shared.tell(outcome)
        closePairingWindowState()
        guard case .paired = outcome else { return }
        isFromAnotherMac = false
        if settings != nil { MacCheck.startedOver = false }
    }

    private func closePairingWindowState() {
        pairing = nil
        pairingTimer?.invalidate()
        pairingTimer = nil
    }

    /// Gives up on a pairing that waits for the other device, and shows a new code.
    func cancelPairing() {
        endPairing()
        beginPairing()
    }

    /// The user compared the digits.
    func answerPairing(_ yes: Bool) {
        guard yes else { return pendingPairing == nil ? network.answer(false) : resolvePairing(accept: false) }
        let candidate = pendingPairing, step = network.pairing
        Task {
            // Whoever is at an unlocked Mac for a minute shouldn't be able to add a device of theirs.
            guard await UserCheck.isOwner(String(localized: "add a device")) else { return }
            // Meanwhile another device may have come in place of the one whose digits were compared.
            guard candidate == pendingPairing, candidate != nil || step == network.pairing else { return }
            pendingPairing == nil ? network.answer(true) : resolvePairing(accept: true)
        }
    }

    private func resolvePairing(accept: Bool) {
        guard let candidate = pendingPairing, !isConfirmingPairing else { return }
        server?.resolvePairing(candidate.id, accept: accept)
        if accept {
            // pairingFinished follows, whatever happens to the phone meanwhile.
            isConfirmingPairing = true
        } else {
            pendingPairing = nil
            pairingOutcome = .declined
            closePairingWindowState()
        }
    }

    // MARK: Removing

    /// Removes a device, and `others` that whoever has it may have added. Returns what went wrong.
    func remove(_ device: Device, _ others: Set<Device.ID> = []) async -> String? {
        guard await UserCheck.isOwner(String(localized: "remove a device")) else { return nil }
        return Self.text(await remove(others.union([device.id])))
    }

    /// The same once the user has confirmed it, like the functions below.
    func remove(_ devices: Set<Device.ID>) async -> NetworkNode.Failure? {
        var ids = devices
        // Let in a moment ago, a phone may not be among the states yet.
        var members = ids.intersection(network.states.map(\.id))
        for old in paired where ids.contains(old.id) || old.netKey.map(ids.contains) == true {
            // On its way to the network, it's in both, and has to be out of both.
            if let key = old.netKey {
                ids.insert(key)
                members.insert(key)
            }
            ids.insert(old.id)
            removedByUser.insert(old.id)
            forget(old.id)
        }
        server?.setTrusted(trustedFingerprints)
        files.drop(ids)
        devicesChanged()
        return members.isEmpty ? nil : await network.remove(members)
    }

    /// "It's mine."
    func adopt(_ device: Device) async -> String? {
        guard await UserCheck.isOwner(String(localized: "add a device")) else { return nil }
        return Self.text(await network.adopt(device.id))
    }

    /// Shares nothing any more, until devices are added again. The others go on without this Mac.
    func leave() async -> String? {
        guard await UserCheck.isOwner(String(localized: "leave your devices")) else { return nil }
        return Self.text(await leaveNow())
    }

    func leaveNow() async -> NetworkNode.Failure? {
        if let problem = await network.leave() { return problem }
        forgetPhones()
        return nil
    }

    /// Begins a new network without anybody in it: the only way out if somebody else controls a device in the old one.
    func startOver() async -> String? {
        guard await UserCheck.isOwner(String(localized: "start over")) else { return nil }
        return Self.text(await startOverNow())
    }

    func startOverNow() async -> NetworkNode.Failure? {
        if let problem = await network.startOver() { return problem }
        forgetPhones()
        return nil
    }

    private func forgetPhones() {
        for device in paired {
            removedByUser.insert(device.id)
            forget(device.id)
        }
        server?.setTrusted([])
        devicesChanged()
    }

    private static func text(_ failure: NetworkNode.Failure?) -> String? {
        switch failure {
        case nil, .noSuchDevice: nil
        case .notAllowed: String(localized: "This Mac may not change the network. Do it on another device.")
        case .networkFull: String(localized: "The network has had too many changes. Choose Start Over and add your devices again.")
        case .stillIn: String(localized: "The device is still in the network. Choose Start Over and add your devices again.")
        case .wasRemoved, .noPort: String(localized: "It didn’t work")
        }
    }

    private func devicesChanged() {
        // A phone on its way to the network is in the list only once, but is known there already.
        files.keepOnly(devices + network.states.map(\.device))
        network.setAlongside(alongside)
        watchPasteboardIfNeeded()
    }

    /// Phones that share the clipboard with this Mac and aren't in the network yet.
    private var alongside: Int { paired.count { $0.netKey == nil } }

    var macFingerprintShort: String {
        guard let fp = identity?.fingerprint.hexString else { return "—" }
        return stride(from: 0, to: 16, by: 4).map { i in
            String(fp[fp.index(fp.startIndex, offsetBy: i)..<fp.index(fp.startIndex, offsetBy: i + 4)])
        }.joined(separator: " ")
    }

    func openPasteboardPrivacySettings() { openPrivacySettings("Privacy_Pasteboard") }
    func openLocalNetworkSettings() { openPrivacySettings("Privacy_LocalNetwork") }

    func openPrivacySettings(_ pane: String) {
        let urls = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)",
            "x-apple.systempreferences:com.apple.preference.security?\(pane)",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
        ]
        for string in urls {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// Puts the pairing link on the clipboard, for phones that can't scan. Marked as our own and secret, so it
    /// isn't synced or kept by clipboard managers.
    func copyPairingLink() {
        let link: String? = if case .code(let code) = network.pairing { code.link } else { pairing?.invite.url.absoluteString }
        if let link { pasteboard.write(.text(link, origin: deviceId, sensitive: true)) }
    }

    /// Only for this Mac: the other devices have no use for it.
    func copyCommandLineSetup(_ line: String) { pasteboard.write(.text(line, origin: deviceId)) }
}

/// Suppresses echoes (content we just sent or received coming back through another path, e.g. the
/// Android emulator's host-clipboard bridge) without blocking a deliberate re-copy later on.
struct EchoGuard {
    private var hash: String?
    private var at = Date.distantPast
    private let window: TimeInterval = 15

    func shouldSuppress(_ h: String) -> Bool { h == hash && Date().timeIntervalSince(at) < window }
    mutating func note(_ h: String) { hash = h; at = Date() }
    mutating func reset() { hash = nil }
}
