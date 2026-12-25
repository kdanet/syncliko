import Foundation
import Observation
import Synchronization
import SynclikoNetwork
import SynclikoProtocol
import SynclikoTransport

/// This Mac's place in the network of devices (version 2 of the protocol, docs/network): runs its node and turns what that says into what the app
/// shows. Phones with Syncliko 0.5 and older come through `SyncServer`; AppModel brings both together.
@MainActor
@Observable
final class NetworkCenter {
    // MARK: State shown in the UI

    private(set) var states: [DeviceState] = []
    /// Dropped out with the device that had added them: "Are these yours?"
    private(set) var orphans: [Device] = []
    /// This Mac hasn't left its network or been removed from it.
    private(set) var isMember = false
    /// This Mac shares the network with others or did: there is something to leave.
    var isInUse: Bool { !states.isEmpty || !orphans.isEmpty }
    /// Why the node doesn't run.
    private(set) var failure: String?
    /// The devices are known, which takes a moment after the start.
    private(set) var isKnown = false
    private(set) var port: UInt16?
    /// What a server wants from the user.
    private(set) var requests: [ClipRequest] = []
    /// What servers copied: shown, not put on the clipboard.
    private(set) var offers: [Offer] = []
    /// Something the user should know, until dismissed.
    var notice: Notice?
    /// The devices removed last, while some that stay haven't heard of it.
    private(set) var removed: [String] = []
    var unaware: [String] { removed.isEmpty ? [] : states.filter { !$0.isInformed && $0.device.kind != .server }.map(\.device.name) }

    /// Where the pairing window is, if it isn't at an old code (see AppModel).
    private(set) var pairing: PairingStep?
    /// Computers around that are open for pairing, too.
    private(set) var nearby: [Device] = []

    /// A server asks for the clipboard.
    struct ClipRequest: Identifiable, Equatable {
        let id: Device.ID
        let name: String
    }

    struct Offer: Identifiable {
        var id: String { clip.id }
        let clip: Clip
        let from: String
    }

    struct Notice: Equatable {
        let title: String
        let message: String
    }

    // MARK: What the app does about it

    /// Devices changed. `missing` are those of `expected` that aren't in the network any more.
    @ObservationIgnored var onChange: (_ missing: Set<Device.ID>) -> Void = { _ in }
    /// Devices that AppModel let in and still knows over version 1, too.
    @ObservationIgnored var expected: () -> Set<Device.ID> = { [] }
    /// `apply`: it belongs on the clipboard, otherwise only in Recent.
    @ObservationIgnored var onClip: (Clip, _ from: String, _ apply: Bool) -> Void = { _, _, _ in }
    @ObservationIgnored var onFile: (NetworkTransfer) -> Void = { _ in }
    /// A server asks for the clipboard and may have it, because the user has said so for a while.
    @ObservationIgnored var onAllowed: (ClipRequest) -> Void = { _ in }
    @ObservationIgnored var onOutcome: (PairingOutcome?) -> Void = { _ in }
    /// Two devices show digits, and the user is needed.
    @ObservationIgnored var onCompare: () -> Void = {}

    // MARK: Internals

    /// Gets nil if the node couldn't be started.
    private typealias Command = @Sendable (NetworkNode?) async -> Void
    @ObservationIgnored private var node: NetworkNode?
    /// Commands run one after another, in the order they were given.
    @ObservationIgnored private var commands: AsyncStream<Command>.Continuation?
    /// Zipped folders on their way out, to be deleted afterwards.
    @ObservationIgnored private var temporary: [FileItem.ID: URL] = [:]
    /// Servers that may read the clipboard until then without asking.
    @ObservationIgnored private var allowed: [Device.ID: Date] = [:]
    /// Counts copies made here.
    @ObservationIgnored private var copies = 0
    /// Until then changes of the network don't mean that the Mac is awake.
    @ObservationIgnored private var asleepUntil = Date.distantPast
    @ObservationIgnored private var pairingTimer: Timer?
    /// Counts what the pairing window was asked to do, so that a late answer to something else doesn't show up in it.
    @ObservationIgnored private var attempt = 0

    // MARK: Lifecycle

    func start(_ configuration: NetworkNode.Configuration, isPaused: Bool) {
        let (stream, commands) = AsyncStream.makeStream(of: Command.self)
        self.commands = commands
        setPaused(isPaused)
        Task {
            var node: NetworkNode?
            do {
                node = try await NetworkNode.start(configuration)
            } catch {
                log.error("network: \(String(describing: error), privacy: .public)")
                fail(String(localized: "Syncliko couldn’t join your devices’ network. Restart Syncliko."))
            }
            self.node = node
            Task.detached { [node] in for await command in stream { await command(node) } }
            guard let node else { return }
            port = await node.port
            log.notice("network: listening on port \(self.port ?? 0, privacy: .public)")
            let events = Self.unhurried(node.events())
            await refresh()
            for await event in events { await handle(event) }
        }
    }

    func fail(_ why: String) { failure = why }

    /// Returns when the devices are known, or when they never will be.
    func waitUntilKnown() async {
        if isKnown { return }
        _ = await status()
        await refresh()
        isKnown = true
    }

    /// Keeps the events until the app gets to them; the node drops old ones if there are too many. But progress comes with every piece of a file,
    /// and nobody can read faster than five times a second.
    private nonisolated static func unhurried(_ events: AsyncStream<NetworkNode.Event>) -> AsyncStream<NetworkNode.Event> {
        let (stream, out) = AsyncStream.makeStream(of: NetworkNode.Event.self)
        Task.detached {
            var shown: [String: ContinuousClock.Instant] = [:]
            for await event in events {
                if case .file(let transfer) = event {
                    if transfer.state != .moving {
                        shown[transfer.id] = nil
                    } else if let last = shown[transfer.id], .now - last < .milliseconds(200) {
                        continue
                    } else {
                        shown[transfer.id] = .now
                    }
                }
                out.yield(event)
            }
            out.finish()
        }
        return stream
    }

    /// Before the Mac sleeps. Returns when the others know: macOS waits for that.
    func sleep() {
        asleepUntil = Date(timeIntervalSinceNow: 60)
        waitFor { await $0.sleep() }
    }

    func wake() {
        asleepUntil = .distantPast
        run { await $0.wake() }
    }

    /// Wi-Fi also goes while the Mac falls asleep.
    func networkChanged() { if Date() > asleepUntil { run { await $0.wake() } } }

    /// Before Syncliko quits.
    func stop() { waitFor { await $0.stop() } }

    /// Holds the main thread, which is fine: the node doesn't need it.
    private func waitFor(_ action: @escaping @Sendable (NetworkNode) async -> Void) {
        guard let node else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await action(node)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    private func run(_ command: @escaping @Sendable (NetworkNode) async -> Void) { commands?.yield { if let node = $0 { await command(node) } } }

    /// Nil if the node doesn't run.
    private func ask<T: Sendable>(_ question: @escaping @Sendable (NetworkNode) async -> T) async -> T? {
        guard let commands else { return nil }
        return await withCheckedContinuation { continuation in
            commands.yield { node in
                if let node { continuation.resume(returning: await question(node)) } else { continuation.resume(returning: nil) }
            }
        }
    }

    // MARK: Events

    private func handle(_ event: NetworkNode.Event) async {
        LocalAPI.shared.happened(event)
        switch event {
        case .changed: await refresh()
        case .nearby: await lookAround()
        case .compare(let digits, let name, let os, let devices, let adds, let limited):
            guard pairing != nil else { return } // the window has just been closed
            log.notice("network: comparing with \(name, privacy: .public)")
            setPairing(.compare(Comparison(digits: digits, name: name, os: os, devices: devices, adds: adds, isLimited: limited)))
            if DebugFlags.autoAcceptPairing { answer(true) } else { onCompare() }
        case .paired(let name):
            log.notice("network: paired with \(name, privacy: .public)")
            await refresh()
            setPairing(nil)
            onOutcome(.paired(name))
        case .pairingFailed(let why):
            // The rest is about an attempt that is no longer on the screen, for example one the user has just declined.
            guard pairing?.isUnderWay == true else { return }
            setPairing(nil)
            onOutcome(.problem(why))
        case .joined(let name, let by):
            Notifier.shared.tellDevices(String(localized: "\(name) was added to your devices"), String(localized: "By \(by). Not yours? Remove it in Settings."))
        case .removed(let by):
            let title = String(localized: "This Mac was removed from your devices"), message = String(localized: "\(by) removed it. To share the clipboard again, add the devices again.")
            notice = Notice(title: title, message: message)
            Notifier.shared.tellDevices(title, message)
        case .clip(let clip, let from, let apply):
            // Something may have been copied here while this one was waiting for its turn.
            let copies = copies, isCurrent = apply ? await ask { await $0.isCurrent(clip.id) } == true : false
            // Or while we asked.
            if let clip = Clip(clip) { onClip(clip, from, isCurrent && copies == self.copies) }
        case .offered(let clip, let from):
            guard let clip = Clip(clip) else { return }
            offers = offers.suffix(2) + [Offer(clip: clip, from: from)]
            Notifier.shared.tellOffer(clip, from: from)
        case .asked(let key, let name): asked(key.description, name)
        case .file(let transfer): fileChanged(transfer)
        case .wrongClock(let name, let by):
            notice = Notice(title: String(localized: "The clocks of this Mac and \(name) are \(Int(by.magnitude / 60_000)) min apart"),
                            message: String(localized: "Set both to the right time, or an older copy may replace a newer one."))
        case .cloned(let name):
            notice = Notice(title: String(localized: "Two devices use the key of \(name)"), message: String(localized: "Remove it and add both again."))
        case .refused(let why): log.notice("network: refused: \(why, privacy: .public)")
        case .failure(let why): log.error("network: \(why, privacy: .public)")
        case .delivered: break
        }
    }

    private func refresh() async {
        // Before asking: a device that is let in meanwhile isn't in the answer yet.
        let expected = expected()
        guard let status = await node?.status() else { return }
        states = status.devices.map { member in
            var state = DeviceState(device: Device(member), online: member.link != .away, paused: member.link == .paused, isOff: member.isOff, isInformed: member.isInformed)
            if case .connected(let isOverlay) = member.link { state.route = isOverlay ? .tailscale : .wifi }
            return state
        }
        orphans = status.orphans.map(Device.init)
        isMember = !status.networks.isEmpty
        let online = Set(states.filter(\.online).map(\.id))
        for request in requests where !online.contains(request.id) { Notifier.shared.withdrawRequest(request.id) }
        requests.removeAll { !online.contains($0.id) }
        if unaware.isEmpty { removed = [] }
        isKnown = true
        onChange(expected.subtracting(states.map(\.id)))
    }

    // MARK: Copies

    /// A copy made on this Mac. It has its place among those of the others from the moment it was noticed; its content may come later.
    final class LocalCopy: Sendable {
        fileprivate let unread = Mutex<NetworkNode.Unread?>(nil)
    }

    func copied(ago: TimeInterval = 0) -> LocalCopy {
        let copy = LocalCopy()
        copies += 1
        run { node in
            let unread = await node.copied(ago: .seconds(ago))
            copy.unread.withLock { $0 = unread }
        }
        return copy
    }

    /// Sends the content to everybody, also to those who connect in the next two minutes. `except`: where it came from.
    /// Returns to how many it went, once it did.
    @discardableResult
    func send(_ clip: Clip, as copy: LocalCopy, except: Device.ID? = nil) async -> Int {
        guard let clip = await Self.portable(clip) else { return 0 }
        let except = except.flatMap { DeviceKey($0) }.map { [$0] } ?? []
        return await ask { node in
            guard let unread = copy.unread.withLock(\.self) else { return 0 }
            let count = await node.copy(clip, as: unread, except: except)
            log.notice("network: sent \(clip.kind, privacy: .public) \(clip.content.count) B to \(count)")
            return count
        } ?? 0
    }

    /// Sends something to these devices alone. What was copied last stays what it was.
    func send(_ clip: Clip, only: [Device.ID]) async -> Int {
        let keys = only.compactMap { DeviceKey($0) }
        guard !keys.isEmpty, let clip = await Self.portable(clip) else { return 0 }
        return await ask { node in
            let place = await node.copied(), count = await node.copy(clip, as: place, only: keys)
            await node.takeBack(place)
            return count
        } ?? 0
    }

    /// Asks the others for what was copied last; it comes like any other copy. False if nobody is there.
    func askForClip() async -> Bool { await ask { await $0.ask() } == true }

    /// It was the same content again: the others needn't get it twice.
    func takeBack(_ copy: LocalCopy) {
        run { node in if let unread = copy.unread.withLock(\.self) { await node.takeBack(unread) } }
    }

    /// As it travels: other systems show PNG and JPEG, but hardly HEIC or WebP. In the background, because a big image takes a while.
    @concurrent private nonisolated static func portable(_ clip: Clip) async -> NetworkClip? {
        let isSensitive = clip.header.sensitive
        guard clip.kind == .image else { return clip.text.map { .text($0, isSensitive: isSensitive, createdAt: clip.createdAt) } }
        return ImageTranscoder.portable(clip.content).map { .image($0.data, mime: $0.mime, isSensitive: isSensitive, createdAt: clip.createdAt) }
    }

    func setPaused(_ paused: Bool) { run { await $0.setMode(paused ? .paused : .auto) } }

    /// So many devices share the clipboard through this Mac without being in the network: whoever adds another one should know.
    func setAlongside(_ count: Int) { run { await $0.setAlongside(count) } }

    // MARK: Servers

    private func asked(_ id: Device.ID, _ name: String) {
        let request = ClipRequest(id: id, name: name)
        if let until = allowed[id], until > Date() { return onAllowed(request) }
        requests.removeAll { $0.id == id }
        requests.append(request)
        Notifier.shared.tellRequest(id, name)
    }

    /// Lets a server have what was copied last; `minutes` is for how long it may ask again.
    func give(_ id: Device.ID, minutes: Int = 0) {
        if minutes > 0 { allowed[id] = Date(timeIntervalSinceNow: Double(minutes) * 60) }
        answer(id, true)
    }

    func refuse(_ id: Device.ID) { answer(id, false) }

    private func answer(_ id: Device.ID, _ yes: Bool) {
        requests.removeAll { $0.id == id }
        Notifier.shared.withdrawRequest(id)
        if let key = DeviceKey(id) { run { await $0.give(key, yes) } }
    }

    func dismissOffer(_ id: Offer.ID) { offers.removeAll { $0.id == id } }

    // MARK: Files

    func sendFile(_ file: OutgoingFile, to id: Device.ID) {
        guard let key = DeviceKey(id) else { return }
        if file.deleteWhenDone { temporary[file.id] = file.url }
        // If the device was removed a moment ago, so was the row of the file.
        run { _ = try? await $0.sendFile(file.url, to: key, id: file.id, name: file.name) }
    }

    func cancelFile(_ id: FileItem.ID) { run { await $0.cancelFile(id) } }
    func allowFile(_ id: FileItem.ID) { run { await $0.allowFile(id) } }

    private func fileChanged(_ transfer: NetworkTransfer) {
        switch transfer.state {
        case .done, .failed: if let zip = temporary.removeValue(forKey: transfer.id) { try? FileManager.default.removeItem(at: zip) }
        default: break
        }
        onFile(transfer)
    }

    // MARK: Members

    /// Everything the node knows, straight from it. Nil if it doesn't run.
    func status() async -> NetworkNode.Status? { await ask { await $0.status() } }

    /// Lets in a phone that has proved itself over version 1, and says how it finds this Mac here.
    func admit(_ publicKey: Data, name: String, os: String, again: Bool) async -> Result<SyncServer.NetworkInfo, NetworkNode.Failure>? {
        await ask { node in
            do throws(NetworkNode.Failure) {
                let net = try await node.admit(publicKey, name: name, os: os, again: again)
                return .success(.init(key: node.publicKey, port: await node.port, net: net.description))
            } catch { return .failure(error) }
        }
    }

    func setOn(_ id: Device.ID, _ on: Bool) { if let key = DeviceKey(id) { run { await $0.setDevice(key, on: on) } } }

    /// Removes devices for everybody in the network. Returns what went wrong.
    func remove(_ ids: Set<Device.ID>) async -> NetworkNode.Failure? {
        let names = states.filter { ids.contains($0.id) }.map(\.device.name), keys = Set(ids.compactMap { DeviceKey($0) })
        for id in ids { allowed[id] = nil }
        if let problem = await attempt({ node throws(NetworkNode.Failure) in try await node.remove(keys) }) { return problem }
        removed = names
        await refresh()
        return nil
    }

    /// "It's mine": takes back a device that dropped out with the one that had added it.
    func adopt(_ id: Device.ID) async -> NetworkNode.Failure? {
        guard let key = DeviceKey(id) else { return nil }
        return await attempt { node throws(NetworkNode.Failure) in try await node.adopt([key]) }
    }

    func leave() async -> NetworkNode.Failure? { await attempt { node throws(NetworkNode.Failure) in try await node.leave() } }

    func startOver() async -> NetworkNode.Failure? { await attempt { await $0.startOver() } }

    /// Without a node nothing has happened, and that mustn't look like success: the device would be back after a restart.
    private func attempt(_ action: @escaping @Sendable (NetworkNode) async throws(NetworkNode.Failure) -> Void) async -> NetworkNode.Failure? {
        let result: NetworkNode.Failure?? = await ask { node in
            do throws(NetworkNode.Failure) { try await action(node) } catch { return error }
            return nil
        }
        return result ?? .noPort
    }

    // MARK: Pairing

    /// Shows a code that a phone scans or that is pasted on a computer.
    func showCode() {
        begin(.starting) { try await $0.openPairing() } show: { invite in
            #if DEBUG
            log.notice("pairing invite \(invite.url, privacy: .public)")
            #endif
            return .code(.init(link: invite.url, port: invite.port, hosts: invite.hosts, expiresAt: Date(timeIntervalSinceNow: 300)))
        }
    }

    /// Lets computers nearby find this Mac and shows those that are open for pairing themselves.
    func showNearby() {
        begin(.starting) { try await $0.openPairing(compare: true) } show: { _ in .nearby(until: Date(timeIntervalSinceNow: 120)) }
        Task { await lookAround() }
    }

    private func begin(_ step: PairingStep, _ open: @escaping @Sendable (NetworkNode) async throws -> NetworkInvite,
                       show: @escaping (NetworkInvite) -> PairingStep) {
        attempt += 1
        let attempt = attempt
        setPairing(step)
        Task {
            let invite = await ask { node in
                await node.closePairing()
                return try? await open(node)
            }
            // The window was closed or is somewhere else already; that has closed the pairing, too.
            guard attempt == self.attempt else { return }
            if let invite = invite ?? nil { setPairing(show(invite)) } else {
                setPairing(nil)
                onOutcome(.unavailable)
            }
        }
    }

    /// Goes to the other device: with an invite that was made there, or to one from `nearby`.
    func join(_ whom: NetworkNode.Joining) {
        attempt += 1
        setPairing(.connecting)
        run { node in
            await node.closePairing()
            await node.join(whom)
        }
    }

    /// The user compared the digits. `limited` overrides what the new device asked for.
    func answer(_ yes: Bool, limited: Bool? = nil) {
        guard case .compare(let comparison) = pairing else { return }
        if yes { setPairing(.confirming(comparison)) } else {
            setPairing(nil)
            onOutcome(.declined)
        }
        run { await $0.answer(yes, limited: limited) }
    }

    /// Closes the window for pairing and gives up on what is going on.
    func endPairing() {
        attempt += 1
        guard pairing != nil else { return }
        setPairing(nil)
        run { await $0.closePairing() }
    }

    private func setPairing(_ step: PairingStep?) {
        pairing = step
        if let step { LocalAPI.shared.tell(step) }
        pairingTimer?.invalidate()
        pairingTimer = nil
        guard let end = step?.end else { return }
        pairingTimer = Timer.scheduledTimer(withTimeInterval: end.timeIntervalSinceNow, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let outcome: PairingOutcome? = if case .nearby = self.pairing { .nobodyNearby } else { nil }
                self.endPairing()
                self.onOutcome(outcome)
            }
        }
    }

    func lookAround() async {
        nearby = await node?.nearby().map { Device(id: $0.key.description, name: $0.name, kind: .computer) } ?? []
    }

    #if DEBUG
    func setPreview(_ devices: [DeviceState]) { states = devices }

    func setPreview(orphans: [Device]? = nil, pairing: PairingStep?? = nil, nearby: [Device]? = nil, requests: [ClipRequest]? = nil, offers: [Offer]? = nil,
                    removed: [String]? = nil) {
        if let orphans { self.orphans = orphans }
        if let pairing { self.pairing = pairing }
        if let nearby { self.nearby = nearby }
        if let requests { self.requests = requests }
        if let offers { self.offers = offers }
        if let removed { self.removed = removed }
    }
    #endif
}

/// The steps of adding a device to the network.
enum PairingStep: Equatable {
    struct Code: Equatable {
        let link: String
        let port: UInt16
        let hosts: [String]
        let expiresAt: Date
    }

    /// The code is on its way.
    case starting
    case code(Code)
    /// Two computers pick each other from a list.
    case nearby(until: Date)
    case connecting
    case compare(Comparison)
    /// The user here said yes; now it's up to the other side.
    case confirming(Comparison)

    /// Another device is involved already.
    var isUnderWay: Bool {
        switch self {
        case .connecting, .compare, .confirming: true
        case .starting, .code, .nearby: false
        }
    }

    var end: Date? {
        switch self {
        case .code(let code): code.expiresAt
        case .nearby(let until): until
        default: nil
        }
    }
}

/// Both devices show these digits, and the user says whether they are the same.
struct Comparison: Equatable {
    let digits: String
    let name: String
    let os: String
    var isPhone: Bool { Device.isPhone(os) }
    /// How many will share the clipboard then.
    let devices: Int
    /// This Mac lets the other one in, not the other way round.
    let adds: Bool
    /// The new device is a server and gets only what it's sent.
    let isLimited: Bool
}

extension Clip {
    /// As the rest of the app knows it. Nil for a kind that this version can't show.
    init?(_ clip: NetworkClip) {
        guard let kind = ClipKind(rawValue: clip.kind) else { return nil }
        self = .make(kind: kind, mime: clip.mime, content: clip.content, origin: clip.origin?.description ?? "", sensitive: clip.isSensitive,
                     id: clip.id, createdAt: clip.createdAt)
    }
}
