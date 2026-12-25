import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// A file on its way to or from another device.
public struct NetworkTransfer: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        case waiting
        /// From a limited device: needs an OK, `NetworkNode.allowFile`.
        case asking
        case moving
        /// With its place, if it was received.
        case done(URL?)
        case failed(Failure)
    }

    public enum Failure: Error, Sendable, Equatable {
        case cancelled
        /// No room on the receiving device.
        case noSpace
        case unreadable
        /// The file changed while it was being sent.
        case changed
        case damaged
        /// The sender didn't come back within a day.
        case interrupted
        /// Something went wrong on the other device.
        case failed

        /// What the other device is told.
        var reason: String {
            switch self {
            case .cancelled: "cancelled"
            case .noSpace: "noSpace"
            default: "failed"
            }
        }

        init(reason: String) { self = reason == "cancelled" ? .cancelled : reason == "noSpace" ? .noSpace : .failed }

        init(_ error: any Error, or other: Failure) {
            self = switch error {
            case let failure as Failure: failure
            case let error as CocoaError where error.code == .fileWriteOutOfSpace: .noSpace
            case let error as POSIXError where error.code == .ENOSPC || error.code == .EDQUOT: .noSpace
            default: other
            }
        }
    }

    public let id: String
    public let peer: DeviceKey
    public let name: String
    public let size: UInt64?
    public internal(set) var bytes: UInt64 = 0
    public let isSending: Bool
    public internal(set) var state: State

    var isOver: Bool {
        switch state {
        case .done, .failed: true
        default: false
        }
    }
}

/// The files to and from one device (v1 §7), sent one after another. They outlive its connections. Belongs to the node; the reading and writing
/// happens on a queue per file, so that slow disks hold up nothing else.
struct Files {
    typealias Report = @Sendable (NetworkTransfer) -> Void
    typealias Keep = @Sendable (URL, String) throws -> URL

    private struct Sending {
        let transfer: NetworkTransfer
        let url: URL
        var task: OutgoingFile?
    }

    private static let maxIncoming = 4
    private static let maxHeld = 16

    let peer: DeviceKey
    let folder: URL
    let keep: Keep?
    /// Tells the app at once.
    let tell: Report
    /// Goes to the node first, which passes it on and calls `ended`.
    let report: Report

    private var queue: [Sending] = []
    private var incoming: [String: IncomingFile] = [:]
    private var held: [String: FileOffer] = [:]
    /// Held ones that were allowed while the sender was away. It offers them again.
    private var allowed: Set<String> = []
    private var finished: [String] = []
    /// Given up here, perhaps while the sender was away.
    private var refused: [String] = []

    init(peer: DeviceKey, folder: URL, keep: Keep?, tell: @escaping Report, report: @escaping Report) {
        (self.peer, self.folder, self.keep, self.tell, self.report) = (peer, folder, keep, tell, report)
    }

    /// Whether news about this transfer still counts: it may have been cancelled meanwhile.
    func isActive(_ id: String) -> Bool { incoming[id] != nil || queue.contains { $0.transfer.id == id } }

    mutating func send(_ url: URL, _ id: String?, _ name: String?, _ wire: Wire?) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(UInt64.init)
        let transfer = NetworkTransfer(id: id ?? b64(randomData(16)), peer: peer, name: name ?? url.lastPathComponent, size: size, isSending: true, state: .waiting)
        tell(transfer)
        queue.append(Sending(transfer: transfer, url: url))
        next(wire)
        return transfer.id
    }

    /// Offers the first file in the queue, unless one is on its way.
    private mutating func next(_ wire: Wire?) {
        guard let wire, let first = queue.first, first.task == nil else { return }
        let type = UTType(filenameExtension: first.url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        queue[0].task = OutgoingFile(first.transfer, first.url, wire, report)
        wire.send(.fileOffer(FileOffer(id: first.transfer.id, mime: type, name: first.transfer.name, size: first.transfer.size)))
    }

    /// The device connected: what was interrupted is offered again.
    mutating func attached(_ wire: Wire) {
        detached()
        next(wire)
    }

    mutating func detached() {
        for i in queue.indices {
            queue[i].task?.stop()
            queue[i].task = nil
        }
    }

    /// We are stopping: what has come in so far can't be continued after a restart.
    func discard() { for file in incoming.values { file.cancel() } }

    /// The device doesn't belong here any more.
    mutating func close() {
        for id in queue.map(\.transfer.id) + incoming.keys { cancel(id, nil) }
    }

    mutating func ended(_ transfer: NetworkTransfer, _ wire: Wire?) {
        if transfer.isSending {
            queue.removeAll { $0.transfer.id == transfer.id }
            next(wire)
        } else {
            incoming[transfer.id] = nil
            guard case .done = transfer.state else { return }
            finished.append(transfer.id)
            if finished.count > 64 { finished.removeFirst() }
        }
    }

    mutating func cancel(_ id: String, _ wire: Wire?) {
        var stopped: NetworkTransfer?
        if held[id] != nil || incoming[id] != nil {
            refused.append(id)
            if refused.count > 64 { refused.removeFirst() }
        }
        allowed.remove(id)
        if let offer = held.removeValue(forKey: id) { stopped = transfer(offer, .asking) }
        if let i = queue.firstIndex(where: { $0.transfer.id == id }) {
            let sending = queue.remove(at: i)
            sending.task?.stop()
            stopped = sending.transfer
        }
        if let file = incoming.removeValue(forKey: id) {
            file.cancel()
            stopped = file.offered
        }
        guard var stopped else { return }
        stopped.state = .failed(.cancelled)
        tell(stopped)
        wire?.send(Self.cancel(id, .cancelled))
        next(wire)
    }

    mutating func allow(_ id: String, _ wire: Wire?) {
        guard let offer = held[id] else { return }
        guard let wire else { return _ = allowed.insert(id) }
        held[id] = nil
        accept(offer, wire)
    }

    /// `trusted`: files may come without asking.
    mutating func received(_ message: Message, _ wire: Wire, trusted: Bool) {
        func sending(_ id: String) -> OutgoingFile? { queue.first { $0.transfer.id == id }?.task }
        switch message {
        case .fileOffer(let offer):
            if finished.contains(offer.id) { return wire.send(.fileDone(ItemID(id: offer.id))) }
            if refused.contains(offer.id) { return wire.send(Self.cancel(offer.id, .cancelled)) }
            let isKnown = incoming[offer.id] != nil
            guard isKnown || (offer.id.utf8.count <= 64 && !offer.id.isEmpty && incoming.count < Self.maxIncoming) else { return wire.send(Self.cancel(offer.id, .failed)) }
            // Only what the person has seen: under the same id it may now offer something else.
            if trusted || isKnown || (allowed.remove(offer.id) != nil && held[offer.id] == offer) {
                held[offer.id] = nil
                return accept(offer, wire)
            }
            guard held.count < Self.maxHeld || held[offer.id] != nil else { return wire.send(Self.cancel(offer.id, .failed)) }
            held[offer.id] = offer
            tell(transfer(offer, .asking))
        case .fileAccept(let at), .fileProgress(let at): sending(at.id)?.receive(message)
        case .fileDone(let item): sending(item.id)?.receive(message)
        case .fileCancel(let cancel):
            if let task = sending(cancel.id) { task.receive(message) }
            else if let file = incoming[cancel.id] { file.receive(message) }
            else if let offer = held.removeValue(forKey: cancel.id) { tell(transfer(offer, .failed(.init(reason: cancel.reason)))) }
        case .fileChunk(let at, _): incoming[at.id]?.receive(message)
        case .fileEnd(let end): incoming[end.id]?.receive(message)
        default: break
        }
    }

    private mutating func accept(_ offer: FileOffer, _ wire: Wire) {
        let file = incoming[offer.id] ?? IncomingFile(transfer(offer, .moving), folder, keep, report)
        incoming[offer.id] = file
        file.attach(wire)
    }

    private func transfer(_ offer: FileOffer, _ state: NetworkTransfer.State) -> NetworkTransfer {
        NetworkTransfer(id: offer.id, peer: peer, name: safeName(offer.name), size: offer.size, isSending: false, state: state)
    }

    fileprivate static func cancel(_ id: String, _ why: NetworkTransfer.Failure) -> Message { .fileCancel(FileCancel(id: id, reason: why.reason)) }
}

/// Sends one file over one connection. All state is confined to `queue`.
private final class OutgoingFile: @unchecked Sendable {
    /// So much may be on its way without the receiver having confirmed it.
    private static let window: UInt64 = 2 * 1_048_576

    private let queue = DispatchQueue(label: "syncliko.network.outgoing-file", qos: .utility)
    private var transfer: NetworkTransfer
    private let url: URL
    private let wire: Wire
    private let report: Files.Report
    private var file: FileHandle?
    private var hash = SHA256()
    private var offset: UInt64 = 0
    private var hasEnded = false
    private var isStopped = false

    init(_ transfer: NetworkTransfer, _ url: URL, _ wire: Wire, _ report: @escaping Files.Report) {
        (self.transfer, self.url, self.wire, self.report) = (transfer, url, wire, report)
    }

    func stop() {
        queue.async { [self] in
            isStopped = true
            file = nil
        }
    }

    func receive(_ message: Message) {
        queue.async { [self] in
            guard !isStopped else { return }
            do {
                switch message {
                case .fileAccept(let at) where file == nil:
                    try open(at.offset)
                    try fill()
                case .fileProgress(let at) where file != nil:
                    transfer.bytes = min(max(at.offset, transfer.bytes), offset)
                    report(transfer)
                    try fill()
                case .fileDone:
                    transfer.bytes = transfer.size ?? transfer.bytes
                    finish(.done(nil))
                case .fileCancel(let cancel): throw NetworkTransfer.Failure(reason: cancel.reason)
                default: break
                }
            } catch {
                let failure = NetworkTransfer.Failure(error, or: .unreadable)
                wire.post(Files.cancel(transfer.id, failure))
                finish(.failed(failure))
            }
        }
    }

    private func finish(_ state: NetworkTransfer.State) {
        isStopped = true
        file = nil
        transfer.state = state
        report(transfer)
    }

    /// Opens the file and goes to where the receiver wants to begin. The hash covers all of it.
    private func open(_ start: UInt64) throws {
        // Non-blocking, because opening a named pipe would wait for its other end.
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw NetworkTransfer.Failure.unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { throw NetworkTransfer.Failure.unreadable }
        guard start <= UInt64(status.st_size) else { throw NetworkTransfer.Failure.changed }
        while offset < start {
            guard let data = try file.read(upToCount: Int(min(UInt64(NetworkProtocol.chunk), start - offset))), !data.isEmpty else { throw NetworkTransfer.Failure.changed }
            hash.update(data: data)
            offset += UInt64(data.count)
        }
        self.file = file
        transfer.state = .moving
        transfer.bytes = start
        report(transfer)
    }

    private func fill() throws {
        while let file, !hasEnded, offset - transfer.bytes < Self.window {
            guard let data = try file.read(upToCount: NetworkProtocol.chunk), !data.isEmpty else {
                hasEnded = true
                wire.post(.fileEnd(FileEnd(id: transfer.id, sha256: hex(hash.finalize()), size: offset)), asFile: true)
                return
            }
            hash.update(data: data)
            wire.post(.fileChunk(At(id: transfer.id, offset: offset), data), asFile: true)
            offset += UInt64(data.count)
        }
    }
}

/// Receives one file, over as many connections as it takes. All state is confined to `queue`.
private final class IncomingFile: @unchecked Sendable {
    private static let patience: UInt64 = 86_400_000

    /// As it was offered.
    let offered: NetworkTransfer
    private let queue = DispatchQueue(label: "syncliko.network.incoming-file", qos: .utility)
    private var transfer: NetworkTransfer
    private let folder: URL
    private let keep: Files.Keep?
    private let report: Files.Report
    private var wire: Wire?
    private var file: FileHandle?
    private var hash = SHA256()
    private var isOver = false
    /// What the sender was told in the end.
    private var last: Message?
    private var heard = Clock.running

    /// Out of sight until it's complete.
    private var temporary: URL { folder.appending(path: ".syncliko-" + transfer.id.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }) }

    init(_ transfer: NetworkTransfer, _ folder: URL, _ keep: Files.Keep?, _ report: @escaping Files.Report) {
        (offered, self.transfer, self.folder, self.keep, self.report) = (transfer, transfer, folder, keep, report)
        watch()
    }

    /// The file was offered, for the first time or again after a break: go on where it stopped.
    func attach(_ wire: Wire) {
        // It ended while the connection was changing, so the sender hasn't heard how.
        queue.async { [self] in if isOver, let last { wire.post(last) } }
        step { [self] in
            self.wire = wire
            if file == nil {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data().write(to: temporary)
                file = try FileHandle(forWritingTo: temporary)
            }
            wire.post(.fileAccept(At(id: transfer.id, offset: transfer.bytes)))
            report(transfer)
        }
    }

    func receive(_ message: Message) {
        step { [self] in
            switch message {
            // Another offset is a piece from before a reconnect; what's missing comes again.
            case .fileChunk(let at, let data) where at.offset == transfer.bytes:
                if let size = transfer.size, transfer.bytes + UInt64(data.count) > size { throw NetworkTransfer.Failure.damaged }
                try file?.write(contentsOf: data)
                hash.update(data: data)
                transfer.bytes += UInt64(data.count)
                wire?.post(.fileProgress(At(id: transfer.id, offset: transfer.bytes)))
                report(transfer)
            case .fileEnd(let end):
                guard end.size == transfer.bytes, end.sha256 == hex(hash.finalize()) else { throw NetworkTransfer.Failure.damaged }
                try file?.synchronize()
                try file?.close()
                let place = try keep?(temporary, transfer.name) ?? Self.place(temporary, in: folder, as: transfer.name)
                isOver = true
                conclude(.fileDone(ItemID(id: transfer.id)))
                transfer.state = .done(place)
                report(transfer)
            case .fileCancel(let cancel): throw NetworkTransfer.Failure(reason: cancel.reason)
            default: break
            }
        }
    }

    /// Cancelled here. Reports nothing.
    func cancel() { queue.async { [self] in if !isOver { discard() } } }

    private func step(_ body: @escaping @Sendable () throws -> Void) {
        queue.async { [self] in
            guard !isOver else { return }
            heard = Clock.running
            do { try body() } catch { fail(NetworkTransfer.Failure(error, or: .failed)) }
        }
    }

    private func fail(_ failure: NetworkTransfer.Failure) {
        discard()
        conclude(Files.cancel(transfer.id, failure))
        transfer.state = .failed(failure)
        report(transfer)
    }

    private func conclude(_ message: Message) {
        last = message
        wire?.post(message)
    }

    private func discard() {
        isOver = true
        guard file != nil else { return }
        file = nil
        try? FileManager.default.removeItem(at: temporary)
    }

    /// A sender that doesn't come back within a day has given up.
    private func watch() {
        queue.asyncAfter(deadline: .now() + 3600) { [weak self] in
            guard let self, !isOver else { return }
            if Clock.running.less(heard) > Self.patience { fail(.interrupted) } else { watch() }
        }
    }

    /// Moves a finished file to its place as "name 2.ext" if the name is taken, never over another one.
    private static func place(_ temporary: URL, in folder: URL, as name: String) throws -> URL {
        let dot = name.lastIndex(of: ".").flatMap { $0 == name.startIndex ? nil : $0 } ?? name.endIndex
        for n in 1... {
            let to = folder.appending(path: n == 1 ? name : "\(name[..<dot]) \(n)\(name[dot...])")
            let descriptor = Darwin.open(to.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if descriptor < 0, errno == EEXIST { continue }
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            close(descriptor)
            guard rename(temporary.path(percentEncoded: false), to.path(percentEncoded: false)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return to
        }
        throw NetworkTransfer.Failure.failed
    }
}

/// A name from another device as a file name here: no path, nothing a system would act on. The same rule on every platform.
func safeName(_ name: String) -> String {
    let isEdge: (Unicode.Scalar) -> Bool = { $0 == "." || $0 == " " }
    let clean = name.unicodeScalars.map { $0.properties.generalCategory == .control || #"/\<>:"|?*"#.unicodeScalars.contains($0) ? "_" : $0 }
    var scalars = Array(clean.drop(while: isEdge).reversed().drop(while: isEdge).reversed())
    var length = scalars.reduce(0) { $0 + UTF8.width($1) }
    if length > 200 {
        // The extension says what the file is, so the rest of the name is what gets shorter.
        let suffix = scalars.lastIndex(of: ".").map { Array(scalars[$0...]) }.flatMap { $0.count <= 20 ? $0 : nil } ?? []
        scalars.removeLast(suffix.count)
        while length > 200, let last = scalars.popLast() { length -= UTF8.width(last) }
        scalars += suffix
    }
    var text = String.UnicodeScalarView()
    text.append(contentsOf: scalars)
    let out = String(text)
    if out.isEmpty { return "file" }
    // Names that mean a device on Windows, where the file may go next.
    let stem = out.prefix { $0 != "." }.uppercased()
    let isDevice = ["CON", "PRN", "AUX", "NUL"].contains(stem) || (stem.count == 4 && (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && stem.last?.isASCII == true && stem.last?.isNumber == true)
    return isDevice ? "_" + out : out
}

extension Wire {
    /// From another queue. What one queue posts goes out in order.
    func post(_ message: Message, asFile: Bool = false) {
        queue.async { [self] in asFile ? sendFile(message) : send(message) }
    }
}
