import CryptoKit
import Foundation
import SynclikoProtocol

/// Sends files to one paired device and receives its files (PROTOCOL.md §7), one at a time in each direction. It outlives the
/// device's connections: a file that was cut off waits here and goes on from where it was when the device is back.
///
/// State is confined to `queue`, which is also the queue of the device's sessions. Disks can be slow, so files are read and
/// written on two queues of their own. Whatever comes back from them, or from a session, counts only as long as the file and
/// the connection it was for are still the current ones.
final class FileTransfers: @unchecked Sendable {
    private let queue: DispatchQueue
    private let handling: FileHandling
    private var limits: FileLimits { handling.limits }
    private let onChange: @Sendable (FileTransfer) -> Void
    private let reading = DispatchQueue(label: "syncliko.files.reading", qos: .utility, autoreleaseFrequency: .workItem)
    private let writing = DispatchQueue(label: "syncliko.files.writing", qos: .utility, autoreleaseFrequency: .workItem)

    private var session: SyncSession?
    private var peer: Hello?
    /// The user paused syncing here: new files wait, those that have begun are finished.
    private var isPaused: Bool

    // Sending
    private var sending: Outgoing?
    private var waiting: [Outgoing] = []
    /// Both of them: everything that isn't through yet.
    private var unsent: [Outgoing] { [sending].compactMap(\.self) + waiting }
    /// Files we gave up on while the peer was away; it's told when it's back.
    private var untoldCancels: [FileCancel] = []

    // Receiving
    private var receiving: Incoming?
    /// An offer we haven't answered yet. It stays here while syncing is paused.
    private var offer: FileOffer?
    /// Files the peer may offer again because it didn't hear how they ended.
    private var finished: [String] = [], cancelled: [String] = []

    init(queue: DispatchQueue, handling: FileHandling, isPaused: Bool, onChange: @escaping @Sendable (FileTransfer) -> Void) {
        self.queue = queue
        self.handling = handling
        self.isPaused = isPaused
        self.onChange = onChange
    }

    private class Item: @unchecked Sendable {
        var transfer: FileTransfer
        var reportedAt = Date.distantPast
        var id: String { transfer.id }

        init(_ transfer: FileTransfer) { self.transfer = transfer }
    }

    private final class Outgoing: Item, @unchecked Sendable {
        enum Phase { case waiting, offered, moving, ended }

        let file: OutgoingFile
        var source: FileSource?
        /// Could be opened, so it can be sent when its turn comes.
        var isReady = false
        var phase = Phase.waiting
        /// The peer knows about it, from this connection or an earlier one.
        var wasOffered = false
        /// The peer accepted it at least once.
        var hasBegun = false

        /// Up to where the file has been read and hashed. Behind `sent` only while the start of the file is hashed again.
        var position = 0
        var digest = SHA256()
        var isReading = false
        /// Sent on this connection or confirmed by the peer before it.
        var sent = 0
        /// Confirmed by the peer on this connection.
        var acked = 0
        /// Digests up to the end of each chunk that isn't confirmed yet. The peer goes on from one of them after a reconnect, and
        /// a big file doesn't have to be read again.
        var checkpoints: [Int: SHA256] = [:]

        /// Since when the peer has owed us an answer.
        var waitingSince = Date()
        /// The most that was ever confirmed, and how many times in a row the peer went silent without getting beyond it.
        var record = 0
        var silences = 0

        init(_ file: OutgoingFile) {
            self.file = file
            super.init(FileTransfer(id: file.id, name: file.name, mime: file.mime, size: nil, direction: .sending))
        }
    }

    private final class Incoming: Item, @unchecked Sendable {
        var offer: FileOffer
        let file: PartialFile
        /// The connection on which it was offered last.
        var session: SyncSession?
        /// Where the next chunk has to start. Ahead of `transfer.bytes` by what is still being written.
        var position = 0
        /// All of it is here and is being put in its place.
        var isComplete = false

        init(_ offer: FileOffer, file: PartialFile) {
            self.offer = offer
            self.file = file
            super.init(FileTransfer(id: offer.id, name: offer.name, mime: offer.mime, size: offer.size, direction: .receiving))
        }
    }

    // MARK: - Connections

    /// The device said hello on a new connection. It may have replaced one that we still thought was alive.
    func attach(_ session: SyncSession, peer: Hello) {
        if let old = self.session { detach(old) }
        self.session = session
        if peer.supports(Feature.files) { for cancel in untoldCancels { session.send(.fileCancel(cancel)) } }
        untoldCancels = []
        if let item = receiving, !item.isComplete {
            queue.asyncAfter(deadline: .now() + limits.reoffer) { [weak self] in
                guard let self, self.session === session, receiving === item, item.session !== session else { return }
                drop(item, .failed(.failed))
            }
        }
        peerChanged(peer)
    }

    /// The connection is gone. What was moving waits for the next one.
    func detach(_ session: SyncSession) {
        guard self.session === session else { return }
        session.dropFileData()
        self.session = nil
        peer = nil
        offer = nil
        if let item = sending {
            sending = nil
            waiting.insert(item, at: 0)
            item.phase = .waiting
            item.isReading = false
            if item.transfer.state == .moving { report(item, .waiting) }
        }
        if let item = receiving, !item.isComplete, item.transfer.state == .moving { report(item, .waiting) }
    }

    /// The device said hello, for the first time on this connection or because something changed.
    func peerChanged(_ hello: Hello) {
        peer = hello
        failIfUnsupported()
        startNext()
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        answerOffer()
        startNext()
    }

    /// The device was removed: forget everything about its files.
    func discard() {
        session?.dropFileData()
        session = nil
        peer = nil
        offer = nil
        for item in unsent { end(item, nil) }
        untoldCancels = []
        if let item = receiving { drop(item, nil) }
    }

    /// A file message from the device.
    func receive(_ message: Message, from session: SyncSession) {
        guard self.session === session else { return }
        switch message {
        case .fileOffer(let offer): offered(offer)
        case .fileChunk(let chunk, let data): received(data, at: chunk)
        case .fileEnd(let end): received(end)
        case .fileAccept(let start): accepted(start)
        case .fileProgress(let position): confirmed(position)
        case .fileDone(let done):
            guard let item = sending, item.id == done.id else { break }
            item.transfer.bytes = item.transfer.size ?? 0
            end(item, .finished(nil))
        case .fileCancel(let cancel):
            if let item = sending, item.id == cancel.id { end(item, .failed(.init(cancel.reason))) }
            if let item = receiving, item.id == cancel.id { drop(item, .failed(.init(cancel.reason))) }
            if offer?.id == cancel.id { offer = nil }
        default: break
        }
    }

    // MARK: - Sending

    func send(_ file: OutgoingFile) {
        let item = Outgoing(file)
        waiting.append(item)
        report(item, .waiting)
        failIfUnsupported()
        // At once, not when its turn comes: this is when the user can do something about a file that can't be read.
        reading.async { [self] in
            let source = Result { () throws(FileTransfer.Failure) in try FileSource(file.url) }
            queue.async { [self] in
                guard waiting.contains(where: { $0 === item }) else { return }
                switch source {
                case .success(let source):
                    item.isReady = true
                    item.transfer.size = source.size
                    // Hundreds of open files are more than a process may have. The rest are opened again later.
                    if waiting.count(where: { $0.source != nil }) < Self.maxOpenFiles { item.source = source }
                    report(item, .waiting)
                    startNext()
                case .failure(let failure):
                    end(item, .failed(failure))
                }
            }
        }
    }

    /// Cancelled by the user of this device, in either direction.
    func cancel(_ id: String) {
        if let item = unsent.first(where: { $0.id == id }) {
            end(item, nil, telling: .cancelled)
        } else if let item = receiving, item.id == id {
            Self.remember(id, in: &cancelled)
            drop(item, nil, telling: .cancelled)
        }
    }

    private static let maxOpenFiles = 32

    private func failIfUnsupported() {
        guard let peer, !peer.supports(Feature.files) else { return }
        for item in unsent { end(item, .failed(.unsupported)) }
    }

    /// Offers the next file if the last one is through. Once per connection: the peer may take its time to answer.
    private func startNext() {
        guard let session, peer?.supports(Feature.files) == true, sending == nil,
              let item = waiting.first, item.isReady, item.hasBegun || !isPaused else { return }
        waiting.removeFirst()
        sending = item
        let source = item.source, hasBegun = item.hasBegun
        read(item) { () throws(FileTransfer.Failure) in
            if let source, source.isUnchanged { return source }
            // Edited while it waited in the queue: the new version is as good. But not halfway through.
            guard !hasBegun else { throw .changed }
            return try FileSource(item.file.url)
        } then: { [self] source in
            item.source = source
            item.transfer.size = source.size
            item.phase = .offered
            item.wasOffered = true
            item.waitingSince = Date()
            session.send(.fileOffer(FileOffer(id: item.id, name: item.file.name, mime: item.file.mime, size: source.size)))
            watch(item)
        }
    }

    /// The peer has the first `start.offset` bytes. That may be more than it could tell us about before the last connection broke,
    /// or less if it lost some of them.
    private func accepted(_ start: FilePosition) {
        guard let item = sending, item.id == start.id, item.phase == .offered, let source = item.source else { return }
        guard (0...source.size).contains(start.offset) else { return end(item, .failed(.failed), telling: .failed) }
        item.phase = .moving
        item.hasBegun = true
        item.sent = start.offset
        item.acked = start.offset
        if let digest = item.checkpoints[start.offset] {
            item.position = start.offset
            item.digest = digest
        } else {
            item.position = 0
            item.digest = SHA256()
        }
        item.checkpoints = item.checkpoints.filter { $0.key == start.offset }
        item.transfer.bytes = start.offset
        noteProgress(of: item)
        report(item, .moving)
        sendMore(of: item)
    }

    private func confirmed(_ position: FilePosition) {
        guard let item = sending, item.id == position.id, item.phase == .moving || item.phase == .ended,
              position.offset > item.acked, position.offset <= item.sent else { return }
        item.acked = position.offset
        item.checkpoints = item.checkpoints.filter { $0.key >= position.offset }
        noteProgress(of: item)
        reportProgress(of: item, bytes: position.offset)
        sendMore(of: item)
    }

    private func noteProgress(of item: Outgoing) {
        guard item.acked > item.record else { return }
        item.record = item.acked
        item.silences = 0
    }

    /// Reads and sends the next chunk, one at a time, as far as the peer keeps up.
    private func sendMore(of item: Outgoing) {
        guard let session, item.phase == .moving, !item.isReading, let source = item.source else { return }
        let start = item.position, isHashingAgain = start < item.sent
        let count = min(SynclikoProtocol.chunkSize, (isHashingAgain ? item.sent : source.size) - start)
        guard count > 0 else { return finish(item, source, session) }
        guard isHashingAgain || start + count - item.acked <= SynclikoProtocol.fileWindow else { return }
        item.isReading = true
        let digest = item.digest
        read(item) { () throws(FileTransfer.Failure) in
            let data = try source.read(at: start, count: count)
            var digest = digest
            digest.update(data: data)
            return (data, digest)
        } then: { [self] data, digest in
            item.isReading = false
            item.position += count
            item.digest = digest
            if !isHashingAgain {
                if item.sent == item.acked { item.waitingSince = Date() }
                item.sent = item.position
                session.sendFileData(.fileChunk(FilePosition(id: item.id, offset: start), data))
            }
            if item.position == item.sent { item.checkpoints[item.position] = digest }
            sendMore(of: item)
        }
    }

    private func finish(_ item: Outgoing, _ source: FileSource, _ session: SyncSession) {
        item.isReading = true
        read(item) { () throws(FileTransfer.Failure) in
            guard source.isUnchanged else { throw .changed }
        } then: {
            item.phase = .ended
            item.waitingSince = Date()
            session.sendFileData(.fileEnd(FileEnd(id: item.id, size: source.size, sha256: Data(item.digest.finalize()).hexString)))
        }
    }

    /// Closes a connection on which the peer owes an answer about this file but nothing moves at all; the next one goes on from there.
    /// Keeps checking for as long as the file is being sent on this connection.
    private func watch(_ item: Outgoing) {
        let session = session
        queue.asyncAfter(deadline: .now() + limits.silence / 3) { [weak self] in
            guard let self, let session, self.session === session, sending === item else { return }
            guard isSilent(session, about: item) else { return watch(item) }
            detach(session)
            item.silences += 1
            if item.silences == Self.maxSilences { end(item, .failed(.failed), telling: .failed) }
            session.close(reason: "no answer about a file")
        }
    }

    private static let maxSilences = 3

    private func isSilent(_ session: SyncSession, about item: Outgoing) -> Bool {
        // Sending counts, too: a big clip goes first, and the peer has nothing to say until all of it is there.
        let isQuiet = Date().timeIntervalSince(max(item.waitingSince, session.lastReceived, session.lastSent)) > limits.silence
        return switch item.phase {
        case .waiting: false
        case .offered: isQuiet && peer?.paused != true
        case .moving: isQuiet && item.sent > item.acked
        case .ended: item.sent > item.acked ? isQuiet : Date().timeIntervalSince(item.waitingSince) > limits.commit
        }
    }

    /// The file is through, one way or another: `state` is what the user sees, nil if they cancelled it themselves.
    private func end(_ item: Outgoing, _ state: FileTransfer.State?, telling reason: FileCancel.Reason? = nil) {
        if sending === item {
            sending = nil
            session?.dropFileData()
        }
        waiting.removeAll { $0 === item }
        // `watch` may hold the item for a while, and an open file keeps its disk from being ejected.
        item.source = nil
        if let reason, item.wasOffered {
            let cancel = FileCancel(id: item.id, reason: reason)
            if let session { session.send(.fileCancel(cancel)) } else { untoldCancels.append(cancel) }
        }
        if item.file.deleteWhenDone { reading.async { try? FileManager.default.removeItem(at: item.file.url) } }
        if let state { report(item, state) }
        startNext()
    }

    /// Does the slow part of sending on the reading queue and goes on with its result, unless the file was cancelled or the connection
    /// broke meanwhile.
    private func read<T: Sendable>(
        _ item: Outgoing,
        _ work: @escaping @Sendable () throws(FileTransfer.Failure) -> T,
        then proceed: @escaping @Sendable (T) -> Void
    ) {
        let session = session
        reading.async { [self] in
            let result = Result(catching: work)
            queue.async { [self] in
                guard sending === item, self.session === session else { return }
                switch result {
                case .success(let value): proceed(value)
                case .failure(let failure): end(item, .failed(failure), telling: .failed)
                }
            }
        }
    }

    // MARK: - Receiving

    private func offered(_ offer: FileOffer) {
        var offer = offer
        offer.name = FileName.safe(offer.name)
        self.offer = offer
        // The peer has given up on another file it was sending.
        if let item = receiving, item.id != offer.id, !item.isComplete { drop(item, .failed(.failed)) }
        answerOffer()
    }

    /// Only after everything that came before it is written: then it's known how much of the file is here, or that all of it is.
    private func answerOffer() {
        guard offer != nil else { return }
        writing.async { [self] in
            queue.async { [self] in
                guard let session, let offer else { return }
                if finished.contains(offer.id) {
                    session.send(.fileDone(FileDone(id: offer.id)))
                } else if cancelled.contains(offer.id) {
                    session.send(.fileCancel(FileCancel(id: offer.id, reason: .cancelled)))
                } else if let size = offer.size, size < 0 {
                    session.send(.fileCancel(FileCancel(id: offer.id, reason: .failed)))
                } else if isPaused, receiving == nil {
                    return
                } else {
                    accept(offer, from: session)
                }
                self.offer = nil
            }
        }
    }

    private func accept(_ offer: FileOffer, from session: SyncSession) {
        let item = receiving ?? Incoming(offer, file: PartialFile(in: handling.folder))
        receiving = item
        item.offer = offer
        item.transfer.size = offer.size
        item.session = session
        let folder = handling.folder, freeSpace = limits.freeSpace
        write(item) { file in
            try file.open()
            // The size is only what the peer says.
            let needed = min(offer.size.map { $0 - file.written } ?? 0, .max - Self.spareSpace) + Self.spareSpace
            if let free = freeSpace(folder, needed), free < needed { throw FileTransfer.Failure.noSpace }
            return file.written
        } then: { [self] written in
            item.position = written
            item.transfer.bytes = written
            guard self.session === session else { return }
            session.send(.fileAccept(FilePosition(id: item.id, offset: written)))
            report(item, .moving)
        }
    }

    /// Left free on the disk after a file is received.
    private static let spareSpace = 50_000_000

    private func received(_ data: Data, at chunk: FilePosition) {
        guard let session, let item = receiving, item.id == chunk.id, item.session === session, !item.isComplete else { return }
        guard chunk.offset == item.position, data.count <= SynclikoProtocol.chunkSize,
              item.position + data.count - item.transfer.bytes <= SynclikoProtocol.fileWindow,
              item.offer.size.map({ data.count <= $0 - item.position }) ?? true else {
            return drop(item, .failed(.failed), telling: .failed)
        }
        item.position += data.count
        write(item) { file in
            try file.append(data)
            return file.written
        } then: { [self] written in
            // Also written after the connection broke, but then there's nobody to tell.
            guard self.session === session else { return item.transfer.bytes = written }
            session.send(.fileProgress(FilePosition(id: item.id, offset: written)))
            reportProgress(of: item, bytes: written)
        }
    }

    private func received(_ end: FileEnd) {
        guard let session, let item = receiving, item.id == end.id, item.session === session, !item.isComplete else { return }
        guard end.size == item.position, item.offer.size == nil || item.offer.size == end.size else {
            return drop(item, .failed(.failed), telling: .failed)
        }
        item.isComplete = true
        let offer = item.offer, store = handling.store
        write(item) { file in
            try file.finish(sha256: end.sha256) { try store($0, offer) }
        } then: { [self] url in
            receiving = nil
            Self.remember(item.id, in: &finished)
            // The peer may have reconnected since, so this is about the connection there is now.
            self.session?.send(.fileDone(FileDone(id: item.id)))
            item.transfer.size = end.size
            report(item, .finished(url))
        }
    }

    /// Gives up on a file that is being received: `state` is what the user sees, nil if they cancelled it themselves.
    private func drop(_ item: Incoming, _ state: FileTransfer.State?, telling reason: FileCancel.Reason? = nil) {
        receiving = nil
        if let reason {
            session?.send(.fileCancel(FileCancel(id: item.id, reason: reason)))
            // That also answers the peer if it has reconnected and just offered the file again.
            if offer?.id == item.id { offer = nil }
        }
        writing.async { item.file.remove() }
        if let state { report(item, state) }
    }

    /// Does the slow part of receiving on the writing queue and goes on with its result, unless the file was dropped meanwhile.
    private func write<T: Sendable>(
        _ item: Incoming,
        _ work: @escaping @Sendable (PartialFile) throws -> T,
        then proceed: @escaping @Sendable (T) -> Void
    ) {
        writing.async { [self] in
            let result = Result { try work(item.file) }.mapError(FileTransfer.Failure.init(writing:))
            queue.async { [self] in
                guard receiving === item else { return }
                switch result {
                case .success(let value): proceed(value)
                case .failure(let failure): drop(item, .failed(failure), telling: failure.reason)
                }
            }
        }
    }

    /// The last 32, which is more than a peer can have open questions about.
    private static func remember(_ id: String, in list: inout [String]) {
        list.append(id)
        if list.count > 32 { list.removeFirst() }
    }

    // MARK: - Reporting

    private func report(_ item: Item, _ state: FileTransfer.State) {
        item.transfer.state = state
        item.reportedAt = Date()
        onChange(item.transfer)
    }

    /// Progress comes hundreds of times a second; the UI doesn't need all of it. But it should see the last of it.
    private func reportProgress(of item: Item, bytes: Int) {
        item.transfer.bytes = bytes
        if bytes == item.transfer.size || Date().timeIntervalSince(item.reportedAt) >= limits.progressInterval { report(item, .moving) }
    }
}
