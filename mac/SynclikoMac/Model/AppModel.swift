import AppKit
import Network
import Observation
import OSLog
import ServiceManagement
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
    /// Sent to the first device that connects.
    static var sendFile: String? { UserDefaults.standard.string(forKey: "SynclikoSendFile") }
    #else
    static let autoPair = false
    static let autoAcceptPairing = false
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
        String(decoding: content.prefix(2_000), as: UTF8.self)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .prefix(400)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FFFD}"))
    }

    func matches(_ query: String) -> Bool {
        preview.localizedStandardContains(query) || (peerName?.localizedStandardContains(query) ?? false)
    }

    /// The link to open, for a clip that is one.
    var link: URL? {
        guard clip.kind == .url, let text = clip.text else { return nil }
        return URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func == (a: HistoryItem, b: HistoryItem) -> Bool { a.clip.id == b.clip.id && a.date == b.date && a.pinned == b.pinned }
}

/// A paired device as the UI shows it: online or not, and over which network.
struct DeviceState: Identifiable {
    enum Route { case wifi, tailscale }
    var id: String { device.id }
    let device: PairedDevice
    let online: Bool
    let route: Route?
    /// Syncing is paused on that device.
    var paused = false

    var summary: String {
        guard online else {
            // Phones close the connection while their screen is off and reconnect when it turns on. One that
            // hasn't been here for a day has some other reason.
            if let seen = device.lastSeen, Date().timeIntervalSince(seen) > 24 * 3600 {
                return String(localized: "Last connected \(seen.formatted(.relative(presentation: .named)))")
            }
            return String(localized: "Connects when its screen is on")
        }
        if paused { return String(localized: "Syncing is paused on this device") }
        return route == .tailscale ? String(localized: "Connected · Tailscale") : String(localized: "Connected · Wi-Fi")
    }
}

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
    private(set) var devices: [PairedDevice] = []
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
            UserDefaults.standard.set(isPaused, forKey: "paused")
            watchPasteboardIfNeeded()
            server?.setPaused(isPaused)
        }
    }

    /// How many clips Recent keeps besides the pinned ones; 0 keeps none.
    var historyLimit: Int {
        didSet {
            guard historyLimit != oldValue else { return }
            if !isPreview { UserDefaults.standard.set(historyLimit, forKey: "historyLimit") }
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
            guard !isPreview else { return }
            UserDefaults.standard.set(hidesSecrets, forKey: "hidesSecrets")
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
    /// Quick paste offers whatever was copied here, so while it's on every copy goes to Recent, sent or not. Not if macOS
    /// asks about each reading of the clipboard: then only what a phone gets is worth a question.
    var keepsLocalCopies: Bool { !devices.isEmpty && quickPaste.isOn && historyLimit > 0 && !isPaused && pasteboardAccess == .alwaysAllow }

    /// Opens the pairing window; set by the app scene.
    var presentPairingWindow: (() -> Void)?

    // MARK: Internals

    private let deviceStore = DeviceStore()
    private let historyStore = HistoryStore()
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
    /// When the pasteboard changed, until that copy is read. It isn't read while nobody could receive it.
    private var unreadChangeAt: Date?
    /// The same, unless it's too old to deliver. By the clock, because timers stand still while the Mac sleeps.
    private var freshUnreadChange: Date? { unreadChangeAt.flatMap { Date().timeIntervalSince($0) < SynclikoProtocol.latestMaxAge ? $0 : nil } }
    /// Hash of the current copy if it went to Recent before any phone got it.
    private var keptUnsent: String?
    /// Connected devices that take clips right now.
    private var receivers: [ConnectedPeer] { connectedPeers.filter { $0.hello.paused != true } }
    /// When a phone was last taken off pause. What was copied here before that isn't for it: it may have copied something
    /// newer meanwhile, which we don't hear about.
    private var resumedAt: [Data: Date] = [:]
    private var waitingTimer: Timer?
    /// Ids of clips that already arrived. A phone re-sends a clip whose acknowledgement got lost; applying it
    /// again would overwrite whatever was copied here since.
    private var receivedIds: [String] = []
    /// When each connected phone connected.
    private var connectedSince: [Data: Date] = [:]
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
        let mac = MacCheck()
        if mac.isAnotherOne {
            LocalDevice.forgetId()
            deviceStore.save([])
        }
        deviceId = LocalDevice.id
        updates = UpdateChecker()
        quickPaste = QuickPaste()
        files = FileCenter(store: FileStore())
        pasteboard = PasteboardBridge(deviceId: deviceId)
        isPaused = UserDefaults.standard.bool(forKey: "paused")
        historyLimit = UserDefaults.standard.object(forKey: "historyLimit") as? Int ?? 30
        hidesSecrets = UserDefaults.standard.object(forKey: "hidesSecrets") as? Bool ?? true
        devices = deviceStore.load()
        history = historyStore.load()
        start(mac)
        isFromAnotherMac = MacCheck.startedOver && devices.isEmpty
    }

    #if DEBUG
    init(preview devices: [PairedDevice], history: [HistoryItem]) {
        deviceId = "mac-preview"
        updates = UpdateChecker(enabled: false)
        quickPaste = QuickPaste(enabled: false)
        files = FileCenter(store: nil)
        pasteboard = PasteboardBridge(deviceId: deviceId)
        historyLimit = 30
        hidesSecrets = true
        isPreview = true
        self.devices = devices
        self.history = history
        status = .listening(port: SynclikoProtocol.defaultPort)
        pasteboardAccess = .alwaysAllow
        loginItemStatus = .enabled
    }

    func setPreview(devices: [PairedDevice]? = nil, history: [HistoryItem]? = nil, pairing: PairingSession?? = nil,
                    candidate: PairingCandidate?? = nil, outcome: PairingOutcome?? = nil, access: NSPasteboard.AccessBehavior? = nil,
                    removed: [HistoryItem]? = nil, waiting: Bool? = nil, fromAnotherMac: Bool? = nil) {
        if let devices { self.devices = devices }
        if let history { self.history = history }
        if let pairing { self.pairing = pairing }
        if let candidate { pendingPairing = candidate }
        if let outcome { pairingOutcome = outcome }
        if let access { pasteboardAccess = access }
        if let removed { removedClips = removed }
        if let waiting { waitingForPhone = waiting }
        if let fromAnotherMac { isFromAnotherMac = fromAnotherMac }
    }

    /// Lets a preview notice copies on the snapshots' pasteboard.
    func setPreviewWatching(_ on: Bool) {
        pasteboard.onChange = { [weak self] in self?.pasteboardChanged() }
        if on { watchPasteboardIfNeeded() } else { pasteboard.stop() }
    }
    #endif

    /// Paired devices with their live state, connected ones first.
    var deviceStates: [DeviceState] {
        devices.map { device in
            let peer = connectedPeers.first { $0.fingerprint.hexString == device.fingerprintHex }
            let online = peer != nil || previewOnline.contains(device.fingerprintHex)
            let route: DeviceState.Route? = online ? (peer?.isTailscale == true ? .tailscale : .wifi) : nil
            return DeviceState(device: device, online: online, route: route, paused: peer?.hello.paused == true)
        }
        .sorted { $0.online && !$1.online }
    }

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

    var isConnected: Bool { !connectedPeers.isEmpty || !previewOnline.isEmpty }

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
        let server = SyncServer(configuration: .init(
            identity: identity,
            hello: hello,
            preferredPort: savedPort == 0 ? AppEnvironment.defaultPort : savedPort,
            fallbackPort: UInt16(clamping: UserDefaults.standard.integer(forKey: "fallbackPort")),
            bonjourName: AppEnvironment.isUnderTest ? nil : deviceName,
            files: FileHandling(folder: LocalFiles.temporaryFolder, store: LocalFiles.keep)
        )) { [weak self] event in
            // Hop to the main thread preserving event order.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
        }
        self.server = server
        NetworkInterfaces.refreshTailscaleName { [weak server] in server?.refreshEndpoints() }
        server.start(trustedFingerprints: trustedFingerprints) { port in NetworkInterfaces.endpoints(port: port) }

        files.onSend = { [weak server] file, device in Data(hexString: device).map { server?.sendFile(file, to: $0) } }
        files.onCancel = { [weak server] id, device in Data(hexString: device).map { server?.cancelFile(id, with: $0) } }
        pasteboard.onChange = { [weak self] in self?.pasteboardChanged() }
        watchPasteboardIfNeeded()
        refreshPasteboardAccess()

        pathMonitor.pathUpdateHandler = { [weak server] _ in
            let server = server
            NetworkInterfaces.refreshTailscaleName { server?.refreshEndpoints() }
            server?.restartIfNeeded()
            server?.refreshEndpoints()
        }
        pathMonitor.start(queue: .global(qos: .utility))
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.freshUnreadChange == nil { self.forgetWaitingCopy() }
                self.server?.restartIfNeeded()
                self.server?.refreshEndpoints()
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.server?.stop()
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
        pasteboard.stop()
        // What gets copied from here on goes unnoticed. So nothing from before may be sent later: by then it could be
        // the wrong content, or something copied during a pause on purpose.
        forgetWaitingCopy()
        lastLocalClip = nil
        previousClip = nil
    }

    private var trustedFingerprints: Set<Data> {
        Set(devices.compactMap { Data(hexString: $0.fingerprintHex) })
    }

    func refreshPasteboardAccess() {
        pasteboardAccess = pasteboard.accessBehavior
        loginItemStatus = SMAppService.mainApp.status
    }

    /// First launch with nothing paired: show the pairing window right away (menu bar apps have no window).
    func showWelcomeIfNeeded() {
        guard !isPreview, devices.isEmpty, !UserDefaults.standard.bool(forKey: "welcomed") else { return }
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
    private func pasteboardChanged() {
        refreshPasteboardAccess()
        // Whatever is there now, readable or not, replaces the clip a reconnecting phone would have got.
        if let clip = lastLocalClip { previousClip = (clip, lastLocalAt, lastLocalDelivered) }
        lastLocalClip = nil
        keptUnsent = nil
        guard !isPaused, pasteboardAccess != .alwaysDeny else { return }
        unreadChangeAt = Date()
        guard receivers.isEmpty else { return readAndSend() }
        waitForPhone()
        if keepsLocalCopies { keepUnsentCopy() }
    }

    /// Puts a copy that no phone can take right now in Recent. It may still be sent later (see waitForPhone).
    private func keepUnsentCopy() {
        let copiedAt = Date()
        pasteboard.read { [weak self] clip, isCurrent in
            guard let self, let clip, keepsLocalCopies, !echo.shouldSuppress(clip.header.sha256) else { return }
            if isCurrent { keptUnsent = clip.header.sha256 }
            remember(HistoryItem(clip: clip, direction: .sent, peerName: nil, date: copiedAt))
        }
    }

    /// Keeps the unread copy for as long as it's worth delivering.
    private func waitForPhone() {
        waitingForPhone = connectedPeers.isEmpty // a paused phone says so in its own row
        waitingTimer?.invalidate()
        waitingTimer = Timer.scheduledTimer(withTimeInterval: SynclikoProtocol.latestMaxAge, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetWaitingCopy() }
        }
    }

    private func deliverWaitingCopy(to peer: ConnectedPeer) {
        guard let unreadChangeAt, !isPaused, peer.hello.paused != true,
              unreadChangeAt > resumedAt[peer.fingerprint, default: .distantPast] else { return }
        if freshUnreadChange == nil { forgetWaitingCopy() } else { readAndSend(onlyTo: peer) }
    }

    private func forgetWaitingCopy() {
        unreadChangeAt = nil
        waitingForPhone = false
        waitingTimer?.invalidate()
        waitingTimer = nil
    }

    private func readAndSend(onlyTo peer: ConnectedPeer? = nil) {
        let copiedAt = unreadChangeAt ?? Date()
        pasteboard.read { [weak self] clip, isCurrent in
            guard let self else { return }
            guard isCurrent else {
                // Converting a big image can take seconds, and something newer arrived meanwhile. Sending this now would
                // put the older content on the phone, but it was copied, so it belongs in Recent.
                if let clip, !isPaused { remember(HistoryItem(clip: clip, direction: .sent, peerName: nil, date: copiedAt)) }
                return
            }
            // Read (or unreadable: a folder, say). Either way nothing is waiting any more.
            forgetWaitingCopy()
            // With a peer given, this is a copy that phone hasn't seen; another phone may have got it a moment ago.
            guard var clip, !isPaused else { return }
            if peer == nil, echo.shouldSuppress(clip.header.sha256) {
                // The same content again: a phone that missed it can still get the first copy.
                if let previousClip, previousClip.clip.header.sha256 == clip.header.sha256 {
                    (lastLocalClip, lastLocalAt, lastLocalDelivered) = previousClip
                }
                return
            }
            clip.header.createdAt = Int64(copiedAt.timeIntervalSince1970 * 1000)
            echo.note(clip.header.sha256)
            noteCurrent(clip)
            let targets = peer.map { [$0] } ?? receivers
            for target in targets { server?.send(clip, to: target.fingerprint) }
            log.notice("sent \(clip.kind.rawValue, privacy: .public) \(clip.content.count) B to \(targets.count)")
            pulse(.sent)
            // Not if it was in Recent already and the user removed it before the phone came.
            if keptUnsent == clip.header.sha256, !history.contains(where: { $0.clip.header.sha256 == keptUnsent }) { return }
            remember(clip, .sent, peer: targets.isEmpty ? nil : targets.map(\.hello.deviceName).formatted())
        }
    }

    private func received(_ clip: Clip, from peer: ConnectedPeer) {
        log.notice("received \(clip.kind.rawValue, privacy: .public) \(clip.content.count) B from \(peer.hello.deviceName, privacy: .public)")
        // Our own copy coming back would overwrite whatever was copied here since.
        guard !isPaused, clip.header.origin != deviceId, !receivedIds.contains(clip.id) else { return }
        receivedIds = receivedIds.suffix(31) + [clip.id]
        if isOlderThanOurs(clip, from: peer) {
            // Both sides copied something while apart. The newer copy wins on both; this one only goes to Recent.
            pulse(.received)
            remember(clip, .received, peer: peer.hello.deviceName)
            return
        }
        echo.note(clip.header.sha256)
        noteCurrent(clip)
        forgetWaitingCopy()
        pasteboard.write(clip)
        // Forward to other connected devices (phone → Mac → tablet).
        for other in receivers where other.fingerprint != peer.fingerprint {
            server?.send(clip, to: other.fingerprint)
        }
        pulse(.received)
        remember(clip, .received, peer: peer.hello.deviceName)
    }

    /// Whether a clip a phone brings along right after reconnecting was copied before the one we got meanwhile, here or
    /// from another device. Only then: the clocks of two devices are good enough to order copies minutes apart, not seconds.
    private func isOlderThanOurs(_ clip: Clip, from peer: ConnectedPeer) -> Bool {
        // Big clips arrive later than they were offered: allow for a slow link (100 KB/s).
        let window = 5 + Double(clip.content.count) / 100_000
        guard let since = connectedSince[peer.fingerprint], Date().timeIntervalSince(since) < window else { return false }
        if let change = freshUnreadChange { return clip.createdAt < change }
        guard let ours = lastLocalClip, ours.header.origin != peer.hello.deviceId else { return false }
        // The phone has ours already, so what it sends now was copied after that, whatever its clock says. (A big clip
        // may have been on its way since before.)
        if lastLocalDelivered.contains(peer.fingerprint), clip.content.count <= SynclikoProtocol.chunkSize { return false }
        return clip.createdAt < ours.createdAt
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
        historyStore.save(items) { [weak self] mapped in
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

    private func offerUndo(_ removed: [HistoryItem], limit: Int? = nil) {
        removedClips = removed
        undoLimit = limit
        undoTimer?.invalidate()
        undoTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.removedClips = [] }
        }
    }

    func undoRemoval() {
        if let undoLimit { historyLimit = undoLimit } // a higher one: drops nothing, so removedClips stays as it is
        undoLimit = nil
        var items = history
        for removed in removedClips {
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
            if port != server?.configuration.preferredPort { UserDefaults.standard.set(Int(port), forKey: "fallbackPort") }
            log.notice("listening on port \(port, privacy: .public)")
            if pairWhenListening || (DebugFlags.autoPair && pairing == nil) { beginPairing() }
        case .listenerFailed(let message):
            status = .failed(message)
            log.error("listener: \(message, privacy: .public)")
        case .peerConnected(let peer):
            log.notice("connected: \(peer.hello.deviceName, privacy: .public) @ \(peer.address, privacy: .public)")
            connectedPeers.removeAll { $0.fingerprint == peer.fingerprint }
            connectedPeers.append(peer)
            connectedSince[peer.fingerprint] = Date()
            updateDevice(peer)
            // Deliver a copy made while the phone was away, like Universal Clipboard does.
            deliverWaitingCopy(to: peer)
            #if DEBUG
            if let path = unsentTestFile, let device = devices.first(where: { $0.fingerprintHex == peer.fingerprint.hexString }) {
                unsentTestFile = nil
                files.send([URL(fileURLWithPath: path)], to: device)
            }
            #endif
        case .peerUpdated(let peer):
            guard let index = connectedPeers.firstIndex(where: { $0.fingerprint == peer.fingerprint }) else { break }
            if connectedPeers[index].hello.paused == true, peer.hello.paused != true { resumedAt[peer.fingerprint] = Date() }
            connectedPeers[index] = peer
            updateDevice(peer)
        case .peerDisconnected(let fingerprint):
            if let peer = connectedPeers.first(where: { $0.fingerprint == fingerprint }) { updateDevice(peer) }
            connectedPeers.removeAll { $0.fingerprint == fingerprint }
            connectedSince[fingerprint] = nil
        case .clipDelivered(let id, let fingerprint):
            if lastLocalClip?.id == id { lastLocalDelivered.insert(fingerprint) }
            if previousClip?.clip.id == id { previousClip?.delivered.insert(fingerprint) }
        case .clipReceived(let clip, let peer):
            received(clip, from: peer)
        case .file(let transfer, let fingerprint):
            if let device = devices.first(where: { $0.fingerprintHex == fingerprint.hexString }) { files.changed(transfer, with: device) }
        case .requestLatest(let peer):
            // Phones ask after every reconnect. Not while a newer copy is about to be read (see peerConnected), and
            // never a clip the phone made or already got: that would overwrite whatever was copied on it since.
            if !isPaused, freshUnreadChange == nil, let clip = lastLocalClip, clip.header.origin != peer.hello.deviceId,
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
                NSApp.activate()
            }
        case .pairingFinished(let device, let candidateID, _):
            let wasPending = candidateID != nil && pendingPairing?.id == candidateID
            if wasPending {
                pendingPairing = nil
                isConfirmingPairing = false
            }
            if let device {
                devices.removeAll { $0.fingerprintHex == device.fingerprintHex || $0.deviceId == device.deviceId }
                devices.append(device)
                deviceStore.save(devices)
                isFromAnotherMac = false
                MacCheck.startedOver = false
                trustedDevicesChanged()
                pairingOutcome = .paired(device.name)
                closePairingWindowState()
            } else if wasPending {
                // The code is single-use, so the one on screen is dead: say what happened and offer a new one.
                pairingOutcome = .failed
                endPairing()
            }
        }
    }

    /// Remembers a connected device's current name and that it was here just now.
    private func updateDevice(_ peer: ConnectedPeer) {
        guard let index = devices.firstIndex(where: { $0.fingerprintHex == peer.fingerprint.hexString }) else { return }
        devices[index].name = peer.hello.deviceName
        devices[index].lastSeen = Date()
        deviceStore.save(devices)
    }

    // MARK: Pairing

    func beginPairing() {
        // A phone is waiting for an answer; a new code would leave its request hanging.
        guard pendingPairing == nil else { return }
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
    }

    private func closePairingWindowState() {
        pairing = nil
        pairingTimer?.invalidate()
        pairingTimer = nil
    }

    func resolvePairing(accept: Bool) {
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

    func remove(_ device: PairedDevice) {
        devices.removeAll { $0.id == device.id }
        deviceStore.save(devices)
        connectedPeers.removeAll { $0.fingerprint.hexString == device.fingerprintHex }
        trustedDevicesChanged()
    }

    private func trustedDevicesChanged() {
        server?.setTrusted(trustedFingerprints)
        files.keepOnly(devices)
        watchPasteboardIfNeeded()
    }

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
        guard let pairing else { return }
        pasteboard.write(.text(pairing.invite.url.absoluteString, origin: deviceId, sensitive: true))
    }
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
