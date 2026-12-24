import Foundation
import SynclikoTransport

/// A row in Files: a file on its way to or from a device, or one of the latest that are through.
struct FileItem: Identifiable, Codable, Equatable {
    enum State: String, Codable {
        /// A folder is being zipped.
        case preparing
        /// For the files before it, for the device, or for syncing to be resumed.
        case waiting
        case moving
        case finished
        /// Syncliko quit halfway.
        case interrupted
        /// On the other device. One cancelled here just disappears.
        case cancelled
        /// On the receiving device.
        case noSpace
        /// Edited while it was being sent.
        case changed
        case unreadable
        /// Unreadable because macOS keeps Syncliko out of its folder.
        case offLimits
        case notZipped
        /// The device has a Syncliko that takes no files.
        case unsupported
        case failed

        var isUnfinished: Bool { [.preparing, .waiting, .moving].contains(self) }

        init(_ state: FileTransfer.State) {
            self = switch state {
            case .waiting: .waiting
            case .moving: .moving
            case .finished: .finished
            case .failed(.cancelled): .cancelled
            case .failed(.noSpace): .noSpace
            case .failed(.changed): .changed
            case .failed(.unreadable): .unreadable
            case .failed(.unsupported): .unsupported
            case .failed(.failed): .failed
            }
        }
    }

    let id: String
    var name: String
    let direction: HistoryItem.Direction
    let deviceID: PairedDevice.ID
    let deviceName: String
    /// What is sent (for a zip, the folder it's made of), or where the received file is.
    var url: URL?
    var size: Int?
    /// How much of it the receiving device has.
    var bytes = 0
    var state: State
    /// When it was added or, once it's through, when that was.
    var date = Date()

    /// Sending it again makes sense.
    var isUnsent: Bool { direction == .sent && !state.isUnfinished && state != .finished }

    // MARK: Text

    /// Why the file didn't get there; nil if it did or still may.
    var problem: String? {
        switch state {
        case .preparing, .waiting, .moving, .finished: nil
        case .interrupted: String(localized: "Interrupted")
        case .cancelled: String(localized: "Cancelled on \(deviceName)")
        case .noSpace: direction == .sent ? String(localized: "Not enough space on \(deviceName)") : String(localized: "Not enough space on this Mac")
        case .changed: String(localized: "The file changed while it was being sent")
        case .unreadable: String(localized: "Couldn’t read the file")
        case .offLimits: String(localized: "Allow Syncliko to read this folder in Privacy & Security → Files & Folders")
        case .notZipped: String(localized: "Couldn’t zip the folder")
        case .unsupported: String(localized: "Update Syncliko on \(deviceName) to send files to it")
        case .failed: direction == .sent ? String(localized: "Couldn’t send it") : String(localized: "Couldn’t receive it")
        }
    }

    /// What it's doing, or when it got there. `device` is nil if it isn't paired any more. `isNext`: no other file goes before it.
    func caption(device: DeviceState?, isNext: Bool, isPaused: Bool, now: Date) -> String {
        if let problem { return problem }
        switch state {
        case .preparing: return String(localized: "Preparing…")
        case .waiting: return (isNext ? holdup(device: device, isPaused: isPaused) : nil) ?? String(localized: "Queued")
        case .moving: return withDevice(progress)
        default: return withDevice(now.timeIntervalSince(date) < 60
                                   ? String(localized: "just now")
                                   : date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))
        }
    }

    /// What the user has to do before it can go; nil if nothing.
    func holdup(device: DeviceState?, isPaused: Bool) -> String? {
        if state == .moving { return nil }
        // What has begun is finished also during a pause.
        if bytes == 0, isPaused { return String(localized: "Waits until you resume syncing") }
        guard device?.online == true else { return String(localized: "Waiting for \(deviceName). Turn on its screen.") }
        return bytes == 0 && device?.paused == true ? String(localized: "Waits: syncing is paused on \(deviceName)") : nil
    }

    private func withDevice(_ text: String) -> String {
        direction == .received ? String(localized: "From \(deviceName) · \(text)") : String(localized: "To \(deviceName) · \(text)")
    }

    /// "12 of 80 MB"
    private var progress: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        guard let size else { return formatter.string(fromByteCount: Int64(bytes)) }
        let total = formatter.string(fromByteCount: Int64(size))
        // In the same unit, so it's said only once.
        formatter.allowedUnits = size >= 1_000_000_000 ? .useGB : size >= 1_000_000 ? .useMB : size >= 1_000 ? .useKB : .useBytes
        formatter.includesUnit = false
        return String(localized: "\(formatter.string(fromByteCount: Int64(bytes))) of \(total)")
    }
}
