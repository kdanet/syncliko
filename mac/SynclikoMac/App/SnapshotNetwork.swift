#if DEBUG
import AppKit
import SwiftUI
import Synchronization
import SynclikoNetwork
import SynclikoProtocol
import SynclikoTransport
import UniformTypeIdentifiers

/// The network of devices: how it looks, and whether phones come over to it from version 1.
extension Snapshot {
    // MARK: Pictures

    static func renderNetwork(_ model: AppModel, _ fold: Device, _ tablet: Device, _ history: [HistoryItem], _ suffix: String, dark: Bool) {
        let network = model.network
        let studio = Device(id: "studio", name: "Mac Studio", kind: .computer, lastSeen: Date(timeIntervalSinceNow: -7200)), fedora = Device(id: "fedora", name: "Fedora", kind: .computer, addedBy: fold.name)
        let vps = Device(id: "vps", name: "vps-1", kind: .server)
        let states = [
            DeviceState(device: fold, online: true, route: .wifi, isOff: false), DeviceState(device: fedora, online: true, route: .wifi, isOff: false),
            DeviceState(device: vps, online: true, route: .tailscale, isOff: false), DeviceState(device: studio, online: false, isOff: false, isInformed: false),
            DeviceState(device: Device(id: "tab", name: tablet.name), online: false, isOff: true),
        ]
        model.previewOnline = []
        model.setPreview(history: Array(history.prefix(3)))
        network.setPreview(states)
        render(MenuView(), model, "network-menu-\(suffix)", dark: dark)
        render(DevicesSettings(), model, "network-devices-\(suffix)", dark: dark, size: CGSize(width: 500, height: 760))
        network.setPreview(orphans: [Device(id: "old", name: "Old Laptop", kind: .computer, addedBy: "Pixel 7")], removed: ["Pixel 7"])
        render(DevicesSettings(), model, "network-orphans-\(suffix)", dark: dark, size: CGSize(width: 500, height: 760))
        network.setPreview(orphans: [], removed: [])
        render(LostDeviceView(device: fold, others: [fedora, studio, vps]) { _ in }, model, "network-lost-\(suffix)", dark: dark)
        render(LostDeviceView(device: fold, others: []) { _ in }, model, "network-lost-only-\(suffix)", dark: dark)

        network.setPreview(requests: [.init(id: "vps", name: "vps-1")], offers: [.init(clip: .text("systemctl restart caddy && journalctl -fu caddy", origin: "vps"), from: "vps-1")])
        network.notice = .init(title: String(localized: "This Mac was removed from your devices"), message: String(localized: "\("Fedora") removed it. To share the clipboard again, add the devices again."))
        render(MenuView(), model, "network-asks-\(suffix)", dark: dark)
        network.notice = nil
        network.setPreview(requests: [], offers: [])
        model.files.setPreview([
            FileItem(id: "log", name: "backup.log", direction: .received, deviceID: "vps", deviceName: "vps-1", size: 48_000, state: .asking),
            FileItem(id: "deck", name: "Slides.key", direction: .sent, deviceID: "studio", deviceName: "Mac Studio", size: 80_000_000, state: .waiting),
        ])
        render(MenuView(), model, "network-files-\(suffix)", dark: dark)
        model.files.setPreview([])

        func pairing(_ name: String, _ step: PairingStep?, _ outcome: PairingOutcome? = nil, _ view: PairingView = PairingView()) {
            network.setPreview(pairing: .some(step))
            model.setPreview(outcome: .some(outcome))
            render(view, model, "network-pairing-\(name)-\(suffix)", dark: dark)
        }
        // As long as a real one with six addresses.
        let link = "syncliko://pair/" + String(repeating: "AJ7QK2MZ5XWPRT3VBN4H", count: 11)
        let code = PairingStep.code(.init(link: link, port: 47833, hosts: ["192.168.1.20", "fd12:3456::20", "100.101.102.103"], expiresAt: Date(timeIntervalSinceNow: 272)))
        pairing("code", code)
        pairing("paste", code, nil, PairingView(detour: .invite))
        pairing("download", code, nil, PairingView(detour: .download))
        network.setPreview(nearby: [studio, fedora])
        pairing("nearby", .nearby(until: Date(timeIntervalSinceNow: 100)))
        network.setPreview(nearby: [])
        pairing("nearby-none", .nearby(until: Date(timeIntervalSinceNow: 100)))
        pairing("connecting", .connecting)
        let phone = Comparison(digits: "482 913", name: "Pixel 11", os: "android", devices: 3, adds: true, isLimited: false)
        pairing("compare", .compare(phone))
        render(MenuView(), model, "network-menu-compare-\(suffix)", dark: dark)
        pairing("compare-server", .compare(Comparison(digits: "071 554", name: "vps-1", os: "linux", devices: 4, adds: true, isLimited: true)))
        pairing("confirming", .confirming(phone))
        pairing("two-networks", nil, .problem(.twoNetworks))
        pairing("nobody", nil, .nobodyNearby)
        network.setPreview(pairing: .some(nil))
        model.setPreview(outcome: .some(nil))
    }

    // MARK: Rules

    /// A phone on 127.0.0.1 as this Mac sees it: over version 1, and over version 2 if it's a new one.
    private final class Phone: Sendable {
        let name: String
        let identity: TLSIdentity
        let client: SyncClient
        let node: NetworkNode?
        let folder: URL
        /// Text or MIME types that came, in order, with the way they took.
        let got = Mutex<[String]>([])
        /// Those that came again and changed nothing.
        let again = Mutex<[String]>([])
        let refusals = Mutex<[String]>([])
        let files = Mutex<[String]>([])

        var paired: PairedDevice { PairedDevice(fingerprint: identity.fingerprint, deviceId: name, name: name, platform: .android) }

        init(_ name: String, isNew: Bool, isServer: Bool = false) {
            self.name = name
            let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-snapshot-\(name)")
            try? FileManager.default.removeItem(at: folder)
            self.folder = folder
            identity = try! .generate(commonName: name)
            var hello = Hello(deviceId: name, deviceName: name, platform: .android, appVersion: isNew ? "0.6" : "0.5")
            node = isNew ? wait(for: { [folder] in
                var configuration = NetworkNode.Configuration(identity: try! .generate(), store: NetworkFileStore(folder.appending(path: "state.json")), name: name,
                                                              version: "0.6", received: folder.appending(path: "received"))
                (configuration.os, configuration.port, configuration.bind, configuration.discovers, configuration.isHeadless) = ("android", 0, "127.0.0.1", false, isServer)
                return try! await NetworkNode.start(configuration)
            }) : nil
            hello.netKey = node?.publicKey.base64URLEncoded
            client = SyncClient(identity: identity, hello: hello)
            if let events = node?.events() {
                Task.detached { [self] in
                    for await event in events {
                        switch event {
                        case .clip(let clip, _, apply: false): again.withLock { $0.append(clip.text ?? clip.mime) }
                        case .clip(let clip, _, apply: true): got.withLock { $0.append("2 " + (clip.text ?? clip.mime)) }
                        case .file(let file): if case .done(let place?) = file.state { files.withLock { $0.append(place.lastPathComponent) } }
                        case .pairingFailed(let why): refusals.withLock { $0.append("\(why)") }
                        default: break
                        }
                    }
                }
            }
        }

        /// Over version 1. `goesOver`: then does what the new app does with the Mac's answer.
        func connect(_ mac: TLSIdentity, _ port: UInt16, goesOver: Bool = true) {
            try! client.connect(host: "127.0.0.1", port: port, serverFingerprint: mac.fingerprint) { [self] event in
                switch event {
                case .clip(let clip): got.withLock { $0.append("1 " + (clip.text ?? clip.header.mime)) }
                case .remoteError(let error): refusals.withLock { $0.append(error.code.rawValue) }
                case .hello(let hello):
                    guard goesOver, let node, let net = hello.net.flatMap({ Hash($0) }), let key = hello.netKey.flatMap({ Data(base64URLEncoded: $0) }), let port = hello.netPort else { return }
                    Task { await node.expect(net, from: key, name: hello.deviceName, hosts: ["127.0.0.1"], port: UInt16(port)) }
                default: break
                }
            }
        }

        func copy(_ text: String) {
            if let node { wait(for: { _ = await node.copy(.text(text)) }) } else { client.send(.text(text, origin: name)) }
        }

        func has(_ clip: String) -> Bool { got.withLock { $0.contains(clip) } }
        func count(_ text: String) -> Int { got.withLock { $0.count { $0.hasSuffix(" " + text) } } }

        func stop() {
            client.close()
            if let node { wait(for: { await node.stop() }) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// The result of something asynchronous. The main queue goes on meanwhile.
    @discardableResult
    private nonisolated static func wait<T: Sendable>(for action: @escaping @Sendable () async -> T) -> T {
        let box = Box<T>()
        Task.detached { let value = await action(); box.result.withLock { $0 = value } }
        while true {
            if let value = box.result.withLock(\.self) { return value }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    private final class Box<T: Sendable>: Sendable {
        let result = Mutex<T?>(nil)
    }

    static func checkNetwork() {
        let lost = Device(id: "lost", name: "Pixel 7"), mac = Device(id: "mac", name: "Mac mini", kind: .computer)
        let added = Device(id: "a", name: "Laptop", addedBy: "Pixel 7"), byThat = Device(id: "b", name: "Tablet", addedBy: "Laptop"), mine = Device(id: "c", name: "Watch", addedBy: "Mac mini")
        check(LostDeviceView.trusted([byThat, mac, added, mine], without: lost) == ["mac", "c"], "what came through a lost device isn't ticked, however far the way")

        let old = Phone("Old Phone", isNew: false), new = Phone("Pixel", isNew: true), third = Phone("Tablet", isNew: true)
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-snapshot-mac")
        try? FileManager.default.removeItem(at: folder)
        defer {
            for phone in [old, new, third] { phone.stop() }
            try? FileManager.default.removeItem(at: folder)
        }
        var configuration = NetworkNode.Configuration(identity: try! .generate(), store: NetworkFileStore(folder.appending(path: "state.json")), name: "Test Mac",
                                                      version: "0.6", received: folder.appending(path: "received"))
        (configuration.port, configuration.bind, configuration.discovers) = (0, "127.0.0.1", false)
        let identity = try! TLSIdentity.generate(commonName: "Test Mac"), pasteboard = AppEnvironment.pasteboard
        let model = AppModel(testing: identity, [old.paired, new.paired, third.paired], configuration)
        wait { if case .listening = model.status { model.network.port != nil } else { false } }
        guard case .listening(let port) = model.status else { return check(false, "the test Mac listens") }
        func copy(_ text: String) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        func device(_ phone: Phone) -> DeviceState? { model.deviceStates.first { $0.device.name == phone.name } }

        checkComingOver(model, old, new, identity, port)

        // Copies. Each phone gets each of them once, over its own version.
        copy("from the Mac")
        wait { old.has("1 from the Mac") && new.has("2 from the Mac") }
        check(old.has("1 from the Mac") && new.has("2 from the Mac"), "a copy made here reaches old and new phones")
        old.copy("from the old one")
        wait { new.has("2 from the old one") }
        check(new.has("2 from the old one") && pasteboard.string(forType: .string) == "from the old one", "one from an old phone reaches the new one through this Mac")
        new.copy("from the new one")
        wait { old.has("1 from the new one") }
        check(old.has("1 from the new one") && pasteboard.string(forType: .string) == "from the new one", "and the other way round")
        for _ in 0..<4 { settle() }
        let texts = ["from the Mac", "from the old one", "from the new one"]
        check(texts.map(old.count) == [1, 0, 1] && texts.map(new.count) == [1, 1, 0], "nobody gets anything twice or back")
        check(model.history.map(\.clip.text) == ["from the new one", "from the old one", "from the Mac"] && model.history.map(\.peerName) == ["Pixel", "Old Phone", ["Old Phone", "Pixel"].formatted()],
              "Recent has each once, with its device")
        let heic = sampleImage(as: .heic)
        model.restore(HistoryItem(clip: Clip.make(kind: .image, mime: "image/heic", content: heic, origin: "android"), direction: .received, peerName: nil, date: Date()))
        wait { new.has("2 image/jpeg") && old.has("1 image/heic") }
        check(new.has("2 image/jpeg") && old.has("1 image/heic"), "HEIC goes out as JPEG, except to phones that sent it before 0.6")

        // The new phone is away for a moment.
        let id = device(new)!.id
        model.network.setOn(id, false)
        wait { device(new)?.isOff == true && device(new)?.online == false }
        check(device(new)?.summary == String(localized: "Switched off on this Mac"), "a device can be switched off here")
        old.client.close()
        wait { !model.isConnected }
        copy("while nobody was there")
        wait { model.waitingForPhone }
        model.network.setOn(id, true)
        wait(15) { new.has("2 while nobody was there") }
        check(new.has("2 while nobody was there") && !model.waitingForPhone, "a copy made while nobody was there follows")
        old.connect(identity, port)
        wait { device(old)?.online == true }

        checkNetworkFiles(model, new)
        checkRemoving(model, new, third, identity, port)
        check(model.pairingOutcome == nil && old.refusals.withLock(\.isEmpty), "the old phone has noticed nothing of all this")
        // This one removes the phones in the end.
        checkServer(model, copy)
        wait(for: { [network = model.network] in await MainActor.run { network.stop() } })
    }

    private static func checkComingOver(_ model: AppModel, _ old: Phone, _ new: Phone, _ identity: TLSIdentity, _ port: UInt16) {
        func device(_ phone: Phone) -> DeviceState? { model.deviceStates.first { $0.device.name == phone.name } }
        old.connect(identity, port)
        wait { device(old)?.online == true }
        check(model.paired.count == 3 && model.network.states.isEmpty, "a phone with 0.5 connects as before")
        // Files in the list belong to the phone, whatever its id.
        let sent = FileItem(id: "sent", name: "a.txt", direction: .sent, deviceID: new.paired.id, deviceName: new.name, state: .finished)
        model.files.setPreview([sent])
        new.connect(identity, port)
        wait(20) { model.paired.count == 2 && device(new)?.online == true }
        check(model.paired.map(\.name) == ["Old Phone", "Tablet"] && model.network.states.map(\.device.name) == ["Pixel"], "a new phone comes over to the network without a new pairing")
        check(model.deviceStates.filter { $0.device.name == "Pixel" }.count == 1 && model.deviceStates.count == 3, "and is in the list once")
        check(model.files.item("sent")?.deviceID == device(new)?.id, "its files come with it")
        settle()
        check(new.refusals.withLock(\.isEmpty), "the old connection ends without a word about a removal")
        let box = Box<Bool>()
        try! new.client.connect(host: "127.0.0.1", port: port, serverFingerprint: identity.fingerprint) { event in
            if case .hello = event { box.result.withLock { $0 = true } }
            if case .closed = event { box.result.withLock { $0 = $0 ?? false } }
        }
        wait { box.result.withLock { $0 != nil } }
        check(box.result.withLock(\.self) == false, "and its old pairing doesn't open anything any more")
    }

    private static func checkNetworkFiles(_ model: AppModel, _ phone: Phone) {
        guard let device = model.devices.first(where: { $0.name == phone.name }) else { return check(false, "the phone is there") }
        let folder = phone.folder.appending(path: "Trip")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try! Data("text".utf8).write(to: folder.appending(path: "notes.txt"))
        model.files.send([folder.appending(path: "notes.txt"), folder], to: device)
        wait(20) { phone.files.withLock { $0.count == 2 } && model.files.unfinished.isEmpty }
        check(phone.files.withLock { Set($0) == ["notes.txt", "Trip.zip"] } && model.files.items.prefix(2).allSatisfy { $0.state == .finished && $0.deviceID == device.id }, "files and folders go over the network")
        wait { zips.isEmpty }
        check(zips.isEmpty, "the zip is deleted afterwards")

        let mac = wait(for: { await phone.node!.status().devices[0].key }), report = phone.folder.appending(path: "report.sh")
        try! Data("#!/bin/sh".utf8).write(to: report)
        wait(for: { _ = try? await phone.node!.sendFile(report, to: mac) })
        wait(20) { model.files.items.contains { $0.name == "report.sh" && $0.state == .finished } }
        let place = model.files.items.first { $0.name == "report.sh" }?.url
        let mark = (try? place?.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties
        check(place?.deletingLastPathComponent().path == AppEnvironment.downloads.path && mark?[kLSQuarantineAgentNameKey as String] as? String == "Syncliko",
              "a file from the network is put where the others go, marked as a download")
    }

    private static func checkRemoving(_ model: AppModel, _ new: Phone, _ third: Phone, _ identity: TLSIdentity, _ port: UInt16) {
        let isKnown = { model.devices.contains { $0.name == third.name } }
        // It says its key, but doesn't come over yet.
        third.connect(identity, port, goesOver: false)
        wait { model.paired.first { $0.name == third.name }?.netKey != nil }
        check(model.devices.filter { $0.name == third.name }.count == 1 && model.network.states.count == 2, "a phone on its way is in the list once, too")
        let device = model.devices.first { $0.name == third.name }!
        let problem = wait(for: { await model.remove(device) })
        wait { model.network.states.count == 1 }
        check(problem == nil && !isKnown() && model.paired.map(\.name) == ["Old Phone"] && model.network.states.map(\.device.name) == ["Pixel"], "removed on its way, it's out of both")

        // Paired anew with the old code: that was a person, so it's let in again.
        third.client.close()
        model.beginOldPairing()
        wait { model.pairing != nil }
        guard let invite = model.pairing?.invite else { return check(false, "the old code is shown") }
        try! third.client.connect(host: "127.0.0.1", port: port, serverFingerprint: identity.fingerprint, mode: .pairing(token: invite.token)) { _ in }
        wait { model.pendingPairing != nil }
        model.answerPairing(true)
        wait { model.paired.first { $0.name == third.name }?.netKey != nil }
        check(model.pairingOutcome == .paired(third.name) && model.network.states.count == 2, "paired again with the old code, it's on its way again")
        // Now somebody removes it on another device.
        let key = DeviceKey(spki: third.node!.publicKey)
        wait(for: { try? await new.node!.remove([key]) })
        wait { !isKnown() }
        check(!isKnown() && model.paired.map(\.name) == ["Old Phone"] && model.network.notice != nil, "removed on another device, it's out here in both, and the user hears of it")
        model.network.notice = nil
        model.endPairing()
        model.setPreview(outcome: .some(nil))
    }

    private static func checkServer(_ model: AppModel, _ copy: (String) -> Void) {
        let server = Phone("vps-1", isNew: true, isServer: true), pasteboard = AppEnvironment.pasteboard
        defer { server.stop() }
        model.beginPairing()
        wait { if case .code = model.network.pairing { true } else { false } }
        guard case .code(let code) = model.network.pairing else { return check(false, "the code is shown") }
        check(code.link.hasPrefix("syncliko://pair/") && !code.link.contains("?"), "the usual code is one for the network")
        // The invite has this Mac's real addresses, and it listens on none of them here.
        var invite = NetworkInvite(code.link)!
        invite.hosts = ["127.0.0.1"]
        let node = server.node!, link = invite.url
        wait(for: { await node.join(.invite(link)) })
        wait { if case .compare = model.network.pairing { true } else { false } }
        guard case .compare(let comparison) = model.network.pairing else { return check(false, "the digits are shown") }
        check(comparison.isLimited && comparison.adds && comparison.name == "vps-1" && model.isComparing, "a server asks to join as one")
        model.answerPairing(true)
        wait(for: { await node.answer(true) })
        wait { model.pairingOutcome == .paired("vps-1") && model.deviceStates.contains { $0.device.kind == .server && $0.online } }
        check(model.pairingOutcome == .paired("vps-1") && model.network.pairing == nil, "and is paired once both sides said yes")

        copy("hunter2")
        for _ in 0..<4 { settle() }
        check(server.got.withLock(\.isEmpty) && model.history.first?.peerName == ["Old Phone", "Pixel"].formatted(), "it gets nothing by itself, and Recent doesn't say so")
        let before = pasteboard.changeCount
        wait(for: { _ = await node.copy(.text("uptime")) })
        wait { !model.network.offers.isEmpty }
        check(model.network.offers.map(\.clip.text) == ["uptime"] && pasteboard.changeCount == before, "what it copies is offered, not put on the clipboard")
        if let offer = model.network.offers.first { model.take(offer) }
        check(pasteboard.string(forType: .string) == "uptime" && model.network.offers.isEmpty, "until the user takes it")
        settle()
        wait(for: { _ = await node.ask() })
        wait { !model.network.requests.isEmpty }
        settle()
        check(server.got.withLock(\.isEmpty) && model.network.requests.map(\.name) == ["vps-1"], "it asks for the clipboard and waits for the user")
        if let request = model.network.requests.first { model.give(request) }
        wait { server.has("2 uptime") }
        check(server.has("2 uptime") && model.network.requests.isEmpty, "who lets it have it")

        // Only the server is there, so the copy hasn't been read when it asks.
        let others = model.deviceStates.filter { $0.isOff != nil && $0.device.kind != .server }
        for state in others { model.network.setOn(state.id, false) }
        let phones = model.paired.map(Device.init)
        for phone in phones { wait(for: { _ = await model.remove(phone) }) }
        wait { model.deviceStates.filter(\.online).map(\.device.name) == ["vps-1"] }
        copy("read late")
        for _ in 0..<3 { settle() } // it's noticed, and that's all
        wait(for: { _ = await node.ask() })
        wait { !model.network.requests.isEmpty }
        if let request = model.network.requests.first { model.give(request, minutes: 10) }
        wait { server.has("2 read late") }
        check(server.has("2 read late"), "a copy nobody else could get is read when the user says yes")
        wait(for: { _ = await node.ask() })
        wait { !server.again.withLock(\.isEmpty) }
        // It has this copy already, so it comes as one that changes nothing.
        check(server.again.withLock(\.self) == ["read late"] && server.count("read late") == 1 && model.network.requests.isEmpty, "for ten minutes it needn't ask again")
        copy("not read yet")
        for _ in 0..<3 { settle() }
        wait(for: { _ = await node.ask() })
        wait { server.has("2 not read yet") }
        check(server.has("2 not read yet") && model.network.requests.isEmpty, "and gets what was copied since, read or not")
    }
}
#endif
