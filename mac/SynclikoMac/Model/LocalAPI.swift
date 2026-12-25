import AppKit
import SynclikoLocal
import SynclikoNetwork
import SynclikoProtocol

/// Serves the command line (`syncliko` in Contents/Helpers) over a socket that only this user can open; its messages are in SynclikoLocal. It goes
/// through the app's own model, so that what is done there shows up here and the other way round.
///
/// Any program of this user can call it, and gets no more than it could read from Syncliko's folder. What changes who shares the clipboard needs the
/// user, here as in the app.
@MainActor
final class LocalAPI {
    static let shared = LocalAPI()
    private var listener: LocalListener?
    private var conversations: [ObjectIdentifier: Conversation] = [:]
    /// The one that is adding a device.
    fileprivate var pairing: Conversation?

    var isPairing: Bool { pairing != nil }
    /// Somebody wants to know what happens.
    var isWatched: Bool { conversations.values.contains(where: \.isListening) }

    func start(_ model: AppModel) {
        do {
            listener = try LocalListener(AppEnvironment.socket) { [weak model] connection in
                Task { @MainActor in if let model { await self.talk(Conversation(connection, model, self)) } }
            }
        } catch { return log.error("command line: \(String(describing: error), privacy: .public)") }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.listener?.stop() }
        }
    }

    private func talk(_ conversation: Conversation) async {
        conversations[ObjectIdentifier(conversation)] = conversation
        await conversation.run()
        conversations[ObjectIdentifier(conversation)] = nil
    }

    // MARK: News

    func tell(_ news: LocalAnswer) { for conversation in conversations.values where conversation.isListening { conversation.hear(news) } }

    /// The rest comes from where the app deals with it.
    func happened(_ event: NetworkNode.Event) {
        guard isWatched else { return }
        switch event {
        case .changed: tell(.changed)
        case .offered(let clip, let from): if let clip = Clip(clip) { tell(.offered(ClipInfo(clip, from: from))) }
        case .asked(let key, let name): tell(.asked(key: key.description, name: name))
        case .joined(let name, let by): tell(.joined(name: name, by: by))
        case .removed(let by): tell(.removed(by: by))
        case .delivered(let id, let to): tell(.delivered(id: id, to: to))
        case .wrongClock(let name, let by):
            tell(.notice("The clocks of this device and \(name) are \(by.magnitude / 60_000) min apart. After a break an older copy may win."))
        case .cloned(let name): tell(.notice("Two machines use the key of \(name). Remove it and pair both again."))
        case .failure(let why): tell(.notice(why))
        case .refused(let why): for conversation in conversations.values where conversation.isListening { conversation.hearRefusal(why) }
        case .nearby, .compare, .paired, .pairingFailed, .clip, .file: break
        }
    }

    func tell(_ clip: Clip, from name: String, apply: Bool) { if isWatched { tell(.clip(ClipInfo(clip, from: name), apply: apply)) } }

    func tell(_ item: FileItem, _ state: FileItem.State) { if isWatched { tell(.file(FileInfo(item, state))) } }

    func tell(_ step: PairingStep) {
        switch step {
        // An invite is for the one who asked for it.
        case .code(let code): pairing?.hear(.invite(code.link))
        case .nearby: pairing?.hear(.invite(""))
        case .compare(let comparison):
            tellPairing(.compare(digits: comparison.digits, name: comparison.name, os: comparison.os, devices: comparison.devices, adds: comparison.adds,
                                 limited: comparison.isLimited))
        case .starting, .connecting, .confirming: break
        }
    }

    /// Nil: the code has expired.
    func tell(_ outcome: PairingOutcome?) {
        switch outcome {
        case .paired(let name): tellPairing(.done(name: name))
        case .declined: tellPairing(.error(code: "pairing", message: "declined"))
        case .failed: tellPairing(.error(code: "pairing", message: "the connection was lost"))
        case .unavailable: tellPairing(.error(code: "pairing", message: "Syncliko can't accept connections; restart it"))
        case .nobodyNearby: tellPairing(.error(code: "pairing", message: "no device was picked within 2 minutes"))
        case .problem(let why): tellPairing(.error(code: "pairing", message: why.english))
        case nil: tellPairing(.error(code: "pairing", message: "the code has expired"))
        }
    }

    private func tellPairing(_ news: LocalAnswer) {
        if let pairing, !pairing.isListening { pairing.hear(news) }
        tell(news)
    }
}

/// One caller: answers its requests one by one.
@MainActor
private final class Conversation {
    private enum Input: Sendable {
        case request(LocalRequest)
        case nonsense(String)
        case news(LocalAnswer)
        /// A device said no when it was asked for the clipboard.
        case refusal(String)
        /// Nobody has answered. With the number of the question.
        case late(Int)
        case end
    }

    private let connection: LocalConnection
    private let model: AppModel
    private let api: LocalAPI
    private let inputs: AsyncStream<Input>
    private let input: AsyncStream<Input>.Continuation
    /// Requests that came while another one was being answered.
    private var postponed: [Input] = []
    private var questions = 0
    private var isOver = false
    private(set) var isListening = false

    init(_ connection: LocalConnection, _ model: AppModel, _ api: LocalAPI) {
        (self.connection, self.model, self.api) = (connection, model, api)
        // Whoever watches and doesn't read misses something, rather than filling the memory.
        (inputs, input) = AsyncStream.makeStream(of: Input.self, bufferingPolicy: .bufferingNewest(1024))
        Task.detached { [connection, input] in
            while let line = await connection.next() {
                do { input.yield(.request(try LocalJSON.decode(LocalRequest.self, line))) } catch { input.yield(.nonsense(LocalJSON.text(error))) }
            }
            input.yield(.end)
        }
    }

    func hear(_ news: LocalAnswer) { input.yield(.news(news)) }
    func hearRefusal(_ why: String) { input.yield(.refusal(why)) }

    private func next() async -> Input {
        var inputs = inputs.makeAsyncIterator()
        return await inputs.next(isolation: #isolation) ?? .end
    }

    private func say(_ answer: LocalAnswer) async { if await !connection.send(answer) { isOver = true } }

    func run() async {
        while !isOver {
            switch postponed.isEmpty ? await next() : postponed.removeFirst() {
            case .request(let request): if let answer = await answer(request) { await say(answer) }
            case .nonsense(let why): await say(.error(code: "badRequest", message: why))
            case .end: isOver = true
            case .news, .refusal, .late: break
            }
        }
        connection.close()
    }

    /// Nil if there is nobody to answer any more.
    private func answer(_ request: LocalRequest) async -> LocalAnswer? {
        do throws(Refusal) {
            switch request {
            case .status: return .status(await status())
            case .pair(let nearby, let limited):
                return try await pair(limited) { nearby ? model.pairNearby() : model.beginPairing() }
            case .join(let invite?, _, let limited): return try await pair(limited) { model.join(.invite(invite)) }
            case .join(nil, let key, let limited):
                guard let key = key.flatMap({ DeviceKey($0) }) else { throw Refusal("pairing", PairingFailure.badInvite.english) }
                return try await pair(limited) { model.join(.nearby(key)) }
            case .answer: throw Refusal("badRequest", "nothing to answer")
            case .nearby:
                await model.network.lookAround()
                return .nearby(model.network.nearby.map { NearbyDevice(key: $0.id, name: $0.name) })
            case .remove(let wanted):
                let ids = try await find(wanted)
                try await confirm("remove a device")
                try check(await model.remove(ids))
            case .adopt(let wanted):
                let ids = try await find(wanted, amongOrphans: true)
                try await confirm("add a device")
                for id in ids { try check(await model.network.adopt(id)) }
            case .leave:
                try await confirm("leave your devices")
                try check(await model.leaveNow())
            case .startOver:
                try await confirm("start over")
                try check(await model.startOverNow())
            case .turn(let wanted, let on):
                let id = try await find(wanted)
                guard model.network.states.contains(where: { $0.id == id }) else { throw Refusal("refused", "this phone has Syncliko 0.5 or older; update it first") }
                model.network.setOn(id, on)
            case .pause(let on): model.isPaused = on
            case .copy(let data, let mime, let isSecret, let to):
                var only: Set<Device.ID> = []
                for wanted in to { only.insert(try await find(wanted)) }
                let clip = try await Self.clip(data, mime, isSecret, origin: model.deviceId)
                return .sent(devices: await model.copy(clip, only: only))
            case .paste(let asks): return try await paste(asks)
            case .give(let wanted, let yes):
                let id = try await find(wanted)
                guard let device = model.network.states.first(where: { $0.id == id })?.device else { throw Refusal("refused", "this device gets the clipboard anyway") }
                if yes { model.give(.init(id: id, name: device.name)) } else { model.network.refuse(id) }
            case .send(let path, let to):
                let id = try await find(to)
                guard let device = model.devices.first(where: { $0.id == id }), path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
                    throw Refusal("noFile", "no such file")
                }
                return .transfer(id: model.files.send([URL(fileURLWithPath: path)], to: device)[0])
            case .allowFile(let id): if let item = model.files.item(id), item.state == .asking { model.files.accept(item) }
            case .cancelFile(let id): if let item = model.files.item(id), item.state.isUnfinished { model.files.cancel([item]) }
            case .watch:
                await watch()
                return nil
            }
            return .ok
        } catch { return .error(code: error.code, message: error.message) }
    }

    private struct Refusal: Error {
        let code: String
        let message: String
        init(_ code: String, _ message: String) { (self.code, self.message) = (code, message) }
    }

    // MARK: Devices

    private func status() async -> LocalStatus {
        // The app may have been started for this very request.
        await model.network.waitUntilKnown()
        let node = await model.network.status(), members = node?.devices ?? []
        let port: UInt16 = if let node { node.port } else if case .listening(let port) = model.status { port } else { 0 }
        return LocalStatus(
            key: node?.key.description ?? "", name: node?.name ?? model.deviceName, port: port, paused: model.isPaused, limited: node?.isLimited ?? false,
            networks: node?.networks.map(\.description) ?? [],
            devices: model.deviceStates.map { state in
                let member = members.first { $0.key.description == state.id }, old = model.paired.first { $0.id == state.id }
                return DeviceInfo(state, os: member?.os ?? old?.platform.rawValue ?? "", networks: member?.networks.map(\.description) ?? [])
            },
            orphans: node?.orphans.map { orphan in
                DeviceInfo(DeviceState(device: Device(orphan), online: false, isOff: orphan.isOff, isInformed: orphan.isInformed), os: orphan.os, networks: orphan.networks.map(\.description))
            } ?? []
        )
    }

    private func find(_ wanted: String, amongOrphans: Bool = false) async throws(Refusal) -> Device.ID {
        let status = await status()
        do throws(DeviceNotFound) { return try (amongOrphans ? status.orphans : status.devices).find(wanted).key } catch { throw Refusal("noDevice", error.message) }
    }

    private func find(_ wanted: [String], amongOrphans: Bool = false) async throws(Refusal) -> Set<Device.ID> {
        var ids: Set<Device.ID> = []
        for name in wanted { ids.insert(try await find(name, amongOrphans: amongOrphans)) }
        guard !ids.isEmpty else { throw Refusal("noDevice", "which device?") }
        return ids
    }

    /// Touch ID or the password, on the screen of this Mac.
    private func confirm(_ reason: String.LocalizationValue) async throws(Refusal) {
        guard await UserCheck.isOwner(String(localized: reason)) else { throw Refusal("declined", "not confirmed on this Mac") }
    }

    private func check(_ failure: NetworkNode.Failure?) throws(Refusal) {
        switch failure {
        case nil: break
        case .noSuchDevice: throw Refusal("noDevice", "no such device")
        case .notAllowed: throw Refusal("refused", "this device may not do that")
        case .networkFull: throw Refusal("refused", "the network can't take more changes; use `syncliko start-over`")
        case .stillIn: throw Refusal("refused", "the device is still in the network; use `syncliko start-over`")
        case .wasRemoved, .noPort: throw Refusal("refused", "it didn't work")
        }
    }

    // MARK: Adding a device

    /// Passes on how it goes, and the user's answer.
    private func pair(_ limited: Bool?, _ start: () -> Void) async throws(Refusal) -> LocalAnswer? {
        // Asks the node, so it's certain by then whether it runs.
        _ = await model.network.status()
        if let problem = model.pairingProblem { throw Refusal("pairing", problem) }
        guard !api.isPairing, !model.isPairingUnderWay else { throw Refusal("pairing", "Syncliko is adding another device already") }
        start()
        api.pairing = self
        defer { api.pairing = nil }
        while true {
            switch await next() {
            case .news(let news):
                switch news {
                case .invite, .compare: await say(news)
                case .done, .error: return news
                default: break
                }
            case .request(.answer(let yes)):
                guard case .compare = model.network.pairing else {
                    await say(.error(code: "badRequest", message: "nothing to answer"))
                    continue
                }
                if yes {
                    do { try await confirm("add a device") } catch {
                        model.network.answer(false)
                        throw error
                    }
                }
                model.network.answer(yes, limited: limited)
            case .late, .refusal: break
            // Whoever asked has gone, and its code with it.
            case .request, .nonsense, .end:
                isOver = true
                model.endPairing()
                return nil
            }
        }
    }

    // MARK: Clipboard

    /// Images as they travel, PNG or JPEG. In the background, because a big one takes a while.
    @concurrent private nonisolated static func clip(_ data: Data, _ mime: String?, _ isSecret: Bool, origin: String) async throws(Refusal) -> Clip {
        let isTooLarge = data.count > SynclikoProtocol.maxClipSize
        if let mime, mime.hasPrefix("image/"), let image = ImageTranscoder.portable(data) {
            return .make(kind: .image, mime: image.mime, content: image.data, origin: origin, sensitive: isSecret)
        }
        guard mime?.hasPrefix("image/") != true, let text = String(data: data, encoding: .utf8) else {
            throw Refusal("notText", "this is neither text nor an image; use `syncliko send` for files")
        }
        if isTooLarge { throw Refusal("tooLarge", "more than 20 MB; use `syncliko send`") }
        return .text(text, origin: origin, sensitive: isSecret)
    }

    private func paste(_ asks: Bool) async throws(Refusal) -> LocalAnswer? {
        let isLimited = await model.network.status()?.isLimited == true
        if !asks, !isLimited, let copy = await model.currentCopy() { return .clip(ClipInfo(copy.clip, from: copy.from), apply: false) }
        if model.isPaused { throw Refusal("nobody", "syncing is paused") }
        isListening = true
        defer { isListening = false }
        guard await model.network.askForClip() else { throw Refusal("nobody", "none of your devices is connected") }
        questions += 1
        // On a limited device somebody has to tap "Give".
        let question = questions, seconds = isLimited ? 60 : 10
        let alarm = Task { [input] in
            try await Task.sleep(for: .seconds(seconds))
            input.yield(.late(question))
        }
        defer { alarm.cancel() }
        while true {
            let next = await next()
            switch next {
            case .news(.clip(let clip, _)): return .clip(clip, apply: false)
            case .refusal(let why): throw Refusal("declined", why)
            case .late(question): throw Refusal("noAnswer", "nobody gave the clipboard")
            case .news, .late: break
            case .request, .nonsense: postponed.append(next)
            case .end:
                isOver = true
                return nil
            }
        }
    }

    // MARK: Events

    private func watch() async {
        isListening = true
        await say(.ok)
        while !isOver {
            switch await next() {
            case .news(let news): await say(news)
            case .refusal(let why): await say(.notice(why))
            case .end: isOver = true
            case .request, .nonsense, .late: break
            }
        }
        isListening = false
    }
}

// MARK: - What the app knows, as the command line gets it

extension ClipInfo {
    init(_ clip: Clip, from name: String) {
        self.init(id: clip.id, kind: clip.kind.rawValue, mime: clip.header.mime, secret: clip.header.sensitive, copiedAt: clip.header.createdAt, from: name, data: clip.content)
    }
}

extension DeviceInfo {
    init(_ state: DeviceState, os: String, networks: [String]) {
        let link = if state.isOff == true { "off" } else if !state.online { "away" } else if state.paused { "paused" } else if state.route == .tailscale { "overlay" } else { "connected" }
        self.init(key: state.id, name: state.device.name, os: os, state: link, limited: state.device.kind == .server, addedBy: state.device.addedBy,
                  seen: state.device.lastSeen.map { UInt64(max(0, $0.timeIntervalSince1970 * 1000)) } ?? 0, on: state.isOff != true, informed: state.isInformed, networks: networks)
    }
}

extension FileInfo {
    init(_ item: FileItem, _ state: FileItem.State) {
        let word = switch state {
        case .preparing, .waiting: "waiting"
        case .asking: "asking"
        case .moving: "moving"
        case .finished: "done"
        default: "failed"
        }
        let error: String? = switch state {
        case .preparing, .waiting, .asking, .moving, .finished: nil
        case .interrupted: "interrupted"
        case .cancelled: "cancelled"
        case .noSpace: "not enough space there"
        case .changed: "it changed while it was being sent"
        case .unreadable: "it can't be read"
        case .offLimits: "macOS keeps Syncliko out of this folder; allow it in System Settings → Privacy & Security → Files & Folders"
        case .notZipped: "the folder can't be zipped"
        case .unsupported: "the device has a Syncliko that takes no files; update it"
        case .failed: "it didn't work"
        }
        self.init(id: item.id, peer: item.deviceID, name: item.name, size: item.size.map { UInt64(max(0, $0)) }, bytes: UInt64(max(0, item.bytes)), sending: item.direction == .sent,
                  state: word, path: item.direction == .received && state == .finished ? item.url?.path(percentEncoded: false) : nil, error: error)
    }
}

extension PairingFailure {
    /// As the command line says it on every system.
    var english: String {
        switch self {
        case .badInvite: "this isn't a Syncliko invite"
        case .unreachable: "the other device can't be reached"
        case .expired: "the code has expired or was used already"
        case .busy: "the other device is pairing with somebody else"
        case .declined: "declined on the other device"
        case .twoNetworks: "both devices already belong to different networks; let one of them leave its network first"
        case .suspicious: "the check failed: somebody may be interfering. Start again with a new code"
        case .lost: "the connection was lost"
        case .notAllowed: "this device may not add others"
        }
    }
}
