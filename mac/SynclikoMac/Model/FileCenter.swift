import AppKit
import Observation
import SynclikoNetwork
import SynclikoTransport
import UniformTypeIdentifiers

/// Files on their way to and from the other devices, and the latest ones that are through. The transport moves them;
/// this is what comes before it (zipping folders) and after it (the list, notifications).
@MainActor
@Observable
final class FileCenter {
    /// Unfinished ones first, the moving ones on top, then the latest that are through.
    private(set) var items: [FileItem] = []
    /// Items whose file isn't where it was any more.
    private(set) var gone: Set<FileItem.ID> = []

    /// Where the user sent the last files: most likely, the next ones go there, too.
    private(set) var lastDevice: Device.ID?
    private static let lastDeviceKey = "lastFileDevice"

    /// Hands a file to the connection with a device.
    @ObservationIgnored var onSend: (OutgoingFile, Device.ID) -> Void = { _, _ in }
    /// Cancels a file on its way to or from a device.
    @ObservationIgnored var onCancel: (FileItem.ID, Device.ID) -> Void = { _, _ in }
    /// The user wants a file that a server offers.
    @ObservationIgnored var onAccept: (FileItem.ID) -> Void = { _ in }

    /// Nil in UI previews.
    private let store: FileStore?
    @ObservationIgnored private var isSaving = false
    /// Cancelled ones. News about them may still be on the way, for example that the file was finished already.
    @ObservationIgnored private var cancelled: [FileItem.ID: FileItem] = [:]
    /// What the user hasn't been told yet.
    @ObservationIgnored private var news: [FileItem] = []
    @ObservationIgnored private var newsTimer: Timer?
    /// The folder being zipped and what does it.
    @ObservationIgnored private var zipper: (id: FileItem.ID, process: Process)?
    /// Keeps the Mac awake.
    @ObservationIgnored private var activity: (any NSObjectProtocol)?
    @ObservationIgnored private var activityTimer: Timer?

    /// How many are kept once they are through. Not counting files that weren't sent: those stay until the user sends them again
    /// or removes them.
    private static let limit = 3
    /// Two queues, because zipping a folder can take minutes; the rest needn't wait for that.
    private nonisolated static let looking = DispatchQueue(label: "syncliko.files.looking", qos: .userInitiated)
    nonisolated static let zipping = DispatchQueue(label: "syncliko.files.zipping", qos: .userInitiated)

    init(store: FileStore?) {
        self.store = store
        guard let store else { return }
        lastDevice = UserDefaults.standard.string(forKey: Self.lastDeviceKey)
        LocalFiles.removeLeftovers()
        items = store.load()
        set(items.map { item in
            var item = item
            if item.state.isUnfinished { item.state = .interrupted }
            return item
        })
    }

    var unfinished: [FileItem] { items.filter(\.state.isUnfinished) }

    func item(_ id: FileItem.ID) -> FileItem? { items.first { $0.id == id } }

    /// Files go one by one, so only the first one waits for the device itself.
    func isNext(_ item: FileItem) -> Bool {
        items.first { $0.state != .preparing && $0.deviceID == item.deviceID && $0.direction == item.direction }?.id == item.id
    }

    // MARK: Sending

    /// Returns the ids of the new items.
    @discardableResult
    func send(_ urls: [URL], to device: Device) -> [FileItem.ID] {
        remember(device)
        let new = urls.map {
            FileItem(id: UUID().uuidString, name: $0.lastPathComponent, direction: .sent, deviceID: device.id, deviceName: device.name, url: $0, state: .preparing)
        }
        set(items + new)
        // A queue of their own: a sleeping or lost disk may not answer for a while, and files from elsewhere needn't wait for that.
        let checking = DispatchQueue(label: "syncliko.files.checking", qos: .userInitiated)
        for (item, url) in zip(new, urls) { prepare(item.id, url, on: checking) }
        return new.map(\.id)
    }

    func sendAgain(_ item: FileItem, to device: Device) {
        guard let url = item.url else { return }
        remove([item])
        send([url], to: device)
    }

    /// A file goes as it is, a folder as a zip.
    private func prepare(_ id: FileItem.ID, _ url: URL, on checking: DispatchQueue) {
        checking.async {
            let source = LocalFiles.original(of: url)
            guard LocalFiles.isFolder(source) else {
                return DispatchQueue.main.async { MainActor.assumeIsolated { self.prepared(id, source, name: source.lastPathComponent) } }
            }
            Self.zipping.async {
                let zip = Result { try LocalFiles.zip(source) { self.isZipping(id, $0) } }, isOffLimits = LocalFiles.isOffLimits(source)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.zipper = nil
                        switch zip {
                        case .success(let zip): self.prepared(id, zip, name: source.lastPathComponent + ".zip", isZip: true)
                        case .failure(let error):
                            guard let item = self.item(id) else { return } // cancelled
                            log.error("zip: \(String(describing: error), privacy: .public)")
                            self.update(item, to: isOffLimits ? .offLimits : .notZipped)
                        }
                    }
                }
            }
        }
    }

    private nonisolated func isZipping(_ id: FileItem.ID, _ process: Process) {
        DispatchQueue.main.sync {
            MainActor.assumeIsolated {
                // It may have been cancelled while it waited for the folders before it.
                if item(id) == nil { process.terminate() } else { zipper = (id, process) }
            }
        }
    }

    /// Before Syncliko quits: the process would go on without it.
    func stopZipping() {
        Self.zipping.suspend() // or the next folder would begin
        zipper?.process.terminate()
    }

    private func prepared(_ id: FileItem.ID, _ url: URL, name: String, isZip: Bool = false) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { // cancelled meanwhile
            if isZip { try? FileManager.default.removeItem(at: url) }
            return
        }
        // macOS spells "й" in file names as "и" and a separate breve, which other systems don't find in a search.
        items[index].name = name.precomposedStringWithCanonicalMapping
        // Not through set(), which would take seconds for thousands of files. Nothing moves in the list, and after a restart both
        // states are the same.
        items[index].state = .waiting
        keepAwake()
        let item = items[index], mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        onSend(OutgoingFile(id: id, name: item.name, mime: mime, url: url, deleteWhenDone: isZip), item.deviceID)
    }

    // MARK: The list

    func cancel(_ items: [FileItem]) {
        remove(items)
        for item in items {
            cancelled[item.id] = item
            if item.state == .asking { Notifier.shared.withdrawRequest(item.id) }
            onCancel(item.id, item.deviceID)
        }
    }

    /// Takes files off the list. The files themselves stay.
    func remove(_ items: [FileItem]) {
        let ids = Set(items.map(\.id))
        set(self.items.filter { !ids.contains($0.id) })
    }

    func accept(_ item: FileItem) {
        // If the server has gone in the meantime, it comes when it's back.
        update(item, to: .waiting)
        onAccept(item.id)
    }

    /// Drops what was on its way to or from devices that aren't paired any more; the transport has done the same.
    func keepOnly(_ devices: [Device]) { drop(Set(unfinished.map(\.deviceID)).subtracting(devices.map(\.id))) }

    /// The same for the given ones.
    func drop(_ devices: Set<Device.ID>) {
        let left = items.filter { !$0.state.isUnfinished || !devices.contains($0.deviceID) }
        if left.count != items.count { set(left) }
    }

    /// The device goes on under another id, because it came over to the network. Its files stay in the list; what was on its way starts again there.
    func move(_ old: Device.ID, to device: Device) {
        let interrupted = items.filter { $0.deviceID == old && [.waiting, .moving].contains($0.state) }
        set(items.compactMap { item in
            guard item.deviceID == old else { return item }
            if interrupted.contains(where: { $0.id == item.id }) { return nil } // one from there is offered again, too
            var item = item
            item.deviceID = device.id
            return item
        })
        if lastDevice == old { remember(device) }
        let urls = interrupted.filter { $0.direction == .sent }.compactMap(\.url)
        if !urls.isEmpty { send(urls, to: device) }
    }

    private func remember(_ device: Device) {
        lastDevice = device.id
        if store != nil { UserDefaults.standard.set(device.id, forKey: Self.lastDeviceKey) }
    }

    /// News from the transport.
    func changed(_ transfer: FileTransfer, with device: Device) {
        var place: URL?
        if case .finished(let url) = transfer.state { place = url }
        changed(Progress(id: transfer.id, name: transfer.name, direction: transfer.direction == .sending ? .sent : .received, size: transfer.size,
                         bytes: transfer.bytes, state: .init(transfer.state), place: place), with: device)
    }

    /// News from the network.
    func changed(_ transfer: NetworkTransfer, with device: Device) {
        var place: URL?
        if case .done(let url) = transfer.state { place = url }
        changed(Progress(id: transfer.id, name: transfer.name, direction: transfer.isSending ? .sent : .received, size: transfer.size.map { Int(clamping: $0) },
                         bytes: Int(clamping: transfer.bytes), state: .init(transfer.state), place: place), with: device)
    }

    private struct Progress {
        let id: FileItem.ID
        let name: String
        let direction: HistoryItem.Direction
        let size: Int?
        let bytes: Int
        let state: FileItem.State
        let place: URL?
    }

    private func changed(_ transfer: Progress, with device: Device) {
        let direction = transfer.direction, state = transfer.state
        var item: FileItem
        if let known = self.item(transfer.id) {
            item = known
        } else if let known = cancelled[transfer.id] {
            // Too late to cancel it.
            guard state == .finished else { return }
            cancelled[transfer.id] = nil
            item = known
        } else if direction == .received {
            item = FileItem(id: transfer.id, name: transfer.name, direction: direction, deviceID: device.id, deviceName: device.name, state: .waiting)
        } else {
            return
        }
        // Ids of received files come from the other device; it can't take over a row that isn't its own.
        guard item.direction == direction, item.deviceID == device.id else { return }
        item.size = transfer.size
        item.bytes = transfer.bytes
        if let place = transfer.place { item.url = place }
        update(item, to: state)
    }

    /// Everything that happens to a single item.
    private func update(_ item: FileItem, to state: FileItem.State) {
        LocalAPI.shared.tell(item, state)
        let index = items.firstIndex { $0.id == item.id }, wasAsking = index.map { items[$0].state == .asking } == true
        // Only progress: nothing to save or to put in order.
        if let index, items[index].state == state { return items[index] = item }
        var item = item, items = items
        item.state = state
        if !state.isUnfinished { item.date = Date() }
        if let index { items[index] = item } else { items.append(item) }
        // Not a file cancelled on the other device: that was the user, too.
        let isFailure = item.problem != nil && ![.cancelled, .unreadable].contains(state)
        if isFailure || (state == .finished && item.direction == .received) { news.append(item) }
        set(items)
        if state == .moving {
            Notifier.shared.askForPermission()
            Notifier.shared.stopWaiting(for: item.deviceID)
        }
        if state == .asking { Notifier.shared.tellFileRequest(item) } else if wasAsking { Notifier.shared.withdrawRequest(item.id) }
        if state == .unreadable { findReason(item) }
    }

    /// Whether it's macOS that doesn't let us read the file: the user can change that.
    private func findReason(_ item: FileItem) {
        guard let url = item.url else { return }
        Self.looking.async {
            let isOffLimits = LocalFiles.isOffLimits(url), isGone = LocalFiles.isGone(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard self.item(item.id) != nil else { return }
                    if isOffLimits { return self.update(item, to: .offLimits) }
                    if isGone { self.gone.insert(item.id) }
                    self.news.append(item)
                    self.tellNews()
                }
            }
        }
    }

    /// Every change of the list, except for progress.
    private func set(_ new: [FileItem]) {
        let moving = new.filter { $0.state == .moving }, waiting = new.filter { $0.state.isUnfinished && $0.state != .moving }
        var room = Self.limit
        let through = new.filter { !$0.state.isUnfinished }.sorted { $0.date > $1.date }.filter { item in
            if item.isUnsent { return true }
            room -= 1
            return room >= 0
        }
        if LocalAPI.shared.isWatched {
            // Cancelled here, or their device is gone.
            let left = Set(new.map(\.id))
            for item in items where item.state.isUnfinished && !left.contains(item.id) { LocalAPI.shared.tell(item, .cancelled) }
        }
        let awaited = awaitedDevices
        items = moving + waiting + through
        save()
        if !news.isEmpty { tellNews() }
        awaited.subtracting(awaitedDevices).forEach(Notifier.shared.stopWaiting)
        if let zipper, item(zipper.id) == nil { zipper.process.terminate() }
        keepAwake()
    }

    /// Once for all that happens in the same moment: a thousand files may fail together, and saving the list for each would take
    /// seconds.
    private func save() {
        guard let store, !isSaving else { return }
        isSaving = true
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.isSaving = false
                store.save(self.items)
            }
        }
    }

    /// Devices with files on their way to them.
    private var awaitedDevices: Set<Device.ID> { Set(unfinished.filter { $0.direction == .sent }.map(\.deviceID)) }

    /// Keeps the Mac from going to sleep while a folder is being zipped or a file is moving. And for a moment after that: the next
    /// file may be about to begin.
    private func keepAwake() {
        activityTimer?.invalidate()
        if items.contains(where: { $0.state == .preparing || $0.state == .moving }) {
            if activity == nil { activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transferring files") }
        } else if activity != nil {
            activityTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.activity.map(ProcessInfo.processInfo.endActivity)
                    self?.activity = nil
                }
            }
        }
    }

    /// In a moment: files that come one after another are announced together, after the last one.
    private func tellNews() {
        newsTimer?.invalidate()
        newsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tellNewsNow() }
        }
    }

    private func tellNewsNow() {
        let areMoreComing = items.contains { $0.direction == .received && $0.state == .moving }
        let early = areMoreComing ? news.filter { $0.state == .finished } : []
        Notifier.shared.tell(news.filter { !early.contains($0) })
        news = early
    }

    // MARK: Files on the disk

    /// Looks which files are still there. In the background: their disk may be asleep.
    func checkFiles() {
        let places = items.compactMap { item in item.url.map { (id: item.id, url: $0) } }
        Self.looking.async {
            let gone = Set(places.filter { LocalFiles.isGone($0.url) }.map(\.id))
            DispatchQueue.main.async { MainActor.assumeIsolated { self.gone = gone } }
        }
    }

    func open(_ item: FileItem) { ifThere(item) { NSWorkspace.shared.open($0) } }

    func showInFinder(_ item: FileItem) { ifThere(item) { NSWorkspace.shared.activateFileViewerSelecting([$0]) } }

    private func ifThere(_ item: FileItem, _ action: @escaping @MainActor @Sendable (URL) -> Void) {
        guard let url = item.url else { return }
        Self.looking.async {
            let isGone = LocalFiles.isGone(url)
            DispatchQueue.main.async { MainActor.assumeIsolated { if isGone { _ = self.gone.insert(item.id) } else { action(url) } } }
        }
    }

    #if DEBUG
    func setPreview(_ items: [FileItem]) {
        self.items = items
        gone = []
    }
    #endif
}
