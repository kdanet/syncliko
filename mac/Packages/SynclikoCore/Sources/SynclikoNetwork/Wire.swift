import Foundation
import Network
import SynclikoProtocol

/// One connection: reads frames, and writes them with small messages first, then clips, then files. All state is confined to the node's queue.
final class Wire: @unchecked Sendable {
    enum Event: Sendable {
        /// `header`: as it was sent, for pairing.
        case message(Message, header: Data)
        case closed
    }

    private enum Outgoing {
        case message(Message)
        /// A clip whose `age` is filled in when it's written. `at`: when it was copied, on the `running` clock.
        case clip(ClipHeader, Data, at: UInt64)
    }

    let id: Int
    private let connection: NWConnection
    let queue: DispatchQueue
    private var onEvent: (@Sendable (Event) -> Void)?
    private var decoder = FrameDecoder()

    private var control: [Outgoing] = []
    private var clips: [(id: String, content: Data, offset: Int)] = []
    private var files: [Message] = []
    /// Two frames at a time keep the link busy and leave room for an urgent one after them.
    private var inFlight = 0
    private var isClosing = false
    private var isClosed = false

    /// When something last came in or went out, on the `running` clock.
    var heard = Clock.running
    private var written = Clock.running
    /// Small messages that aren't out yet.
    var backlog: Int { control.count }
    /// The peer takes nothing any more.
    var hangs: Bool { inFlight > 0 && Clock.running.less(written) > 30_000 }

    /// Events come on `queue`. The last one is `closed`, unless it was closed here.
    init(id: Int, _ secured: Secured, queue: DispatchQueue, onEvent: @escaping @Sendable (Event) -> Void) {
        self.id = id
        connection = secured.connection
        self.queue = queue
        self.onEvent = onEvent
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.stop()
            default: break
            }
        }
        receive()
    }

    // MARK: - Writing

    func send(_ message: Message) {
        guard !isClosing else { return }
        control.append(.message(message))
        write()
    }

    func send(_ header: ClipHeader, _ content: Data, at: UInt64) {
        guard !isClosing else { return }
        control.append(.clip(header, content, at: at))
        write()
    }

    /// The content of a big clip, for whoever asked for it. Asked again, it goes on from the new place.
    func stream(_ id: String, _ content: Data, from offset: Int) {
        guard !isClosing else { return }
        clips.removeAll { $0.id == id }
        if offset < content.count { clips.append((id, content, offset)) }
        write()
    }

    func sendFile(_ message: Message) {
        guard !isClosing else { return }
        files.append(message)
        write()
    }

    private func next() -> Message? {
        if !control.isEmpty {
            switch control.removeFirst() {
            case .message(let message): return message
            case .clip(var header, let content, let at):
                header.age = Clock.running.less(at)
                return .clip(header, content.count <= NetworkProtocol.chunk ? content : Data())
            }
        }
        if let (id, content, offset) = clips.first {
            let end = min(offset + NetworkProtocol.chunk, content.count)
            if end == content.count { clips.removeFirst() } else { clips[0].offset = end }
            let start = content.startIndex
            return .clipChunk(At(id: id, offset: UInt64(offset)), content[(start + offset)..<(start + end)])
        }
        return files.isEmpty ? nil : files.removeFirst()
    }

    private func write() {
        while !isClosed, inFlight < 2, let message = next() {
            if inFlight == 0 { written = Clock.running }
            inFlight += 1
            connection.send(content: message.frame.encoded(), completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                inFlight -= 1
                written = Clock.running
                if error != nil { stop() } else { write() }
            })
        }
        if isClosing, !isClosed, inFlight == 0 {
            // Everything is out: say so before hanging up.
            isClosed = true
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        }
    }

    /// Hangs up after what has been sent so far, except clips and files. No events follow.
    func close() {
        guard !isClosing else { return }
        isClosing = true
        onEvent = nil
        clips = []
        files = []
        write()
        // Also keeps this object until everything is out.
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            isClosed = true
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }

    /// The connection broke.
    private func stop() {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onEvent?(.closed)
        onEvent = nil
    }

    // MARK: - Reading

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            // What comes after closing is read and dropped, so that the peer still gets our last words.
            guard let self, !isClosed || isClosing else { return }
            if let data, !data.isEmpty, !isClosing {
                heard = Clock.running
                guard let frames = try? decoder.append(data) else { return stop() }
                for frame in frames { read(frame) }
            }
            if isComplete || error != nil { stop() } else { receive() }
        }
    }

    /// Anybody can make us answer. One that asks without reading the answers mustn't fill our memory with them.
    private func reply(_ message: Message) { if backlog < 256 { send(message) } }

    private func read(_ frame: Frame) {
        do throws(Message.BadFrame) {
            let message = try Message(frame)
            switch message {
            case .ping(let ping): reply(.pong(ping))
            default: onEvent?(.message(message, header: frame.header))
            }
        } catch {
            switch error {
            case .unknownType(let type): reply(.error("unknownType", "0x" + hex([type])))
            case .header(let type): reply(.error("badFrame", "0x" + hex([type])))
            }
        }
    }
}

/// Clocks in ms.
enum Clock {
    static var wall: UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }

    /// Also runs while the Mac sleeps, or an old copy would look fresh after waking. The same clock as `ContinuousClock`, as a number.
    /// Far from zero, so that something older than the last start of the Mac has a time, too.
    static var running: UInt64 { (1 << 40) + clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000 }
}
