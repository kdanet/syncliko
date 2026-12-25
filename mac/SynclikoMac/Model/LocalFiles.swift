import CoreServices
import Foundation
import SynclikoProtocol

/// The work on this Mac's disk behind sending and receiving files. All of it can take a while (a sleeping disk, a network
/// volume, a question from macOS), so it's for background queues.
enum LocalFiles {
    /// For what isn't finished: received files that aren't complete and zipped folders on their way out.
    static let temporaryFolder = FileManager.default.temporaryDirectory.appending(path: AppEnvironment.folder, directoryHint: .isDirectory)

    /// Removes what an earlier run left there.
    static func removeLeftovers() { try? FileManager.default.removeItem(at: temporaryFolder) }

    // MARK: Receiving

    /// Puts a received file into Downloads and says where it is now.
    static func keep(_ file: URL, _ offer: FileOffer) throws -> URL { try keep(file, offer.name) }

    static func keep(_ file: URL, _ name: String) throws -> URL {
        try markAsDownloaded(file)
        do {
            return try move(file, to: AppEnvironment.downloads, as: name)
        } catch {
            // The user doesn't let Syncliko into Downloads, or it's on a disk that isn't connected. The file is here all the same, and
            // the list knows where.
            guard let place = try? move(file, to: PrivateFolder.make(AppEnvironment.folder + "/Received"), as: name) else { throw error }
            return place
        }
    }

    /// Moves a file into a folder, as "name 2.ext" if the name is taken. By trying, because looking into Downloads first would
    /// make macOS ask the user whether Syncliko may.
    static func move(_ file: URL, to folder: URL, as name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        var place = folder.appending(path: name, directoryHint: .notDirectory), number = 1
        while true {
            do {
                try FileManager.default.moveItem(at: file, to: place)
                return place
            } catch CocoaError.fileWriteFileExists {
                number += 1
                place = folder.appending(path: "\(stem) \(number)" + (ext.isEmpty ? "" : ".\(ext)"), directoryHint: .notDirectory)
            }
        }
    }

    /// As browsers do: macOS then checks a program before it runs for the first time.
    private static func markAsDownloaded(_ file: URL) throws {
        var file = file, values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String, kLSQuarantineAgentNameKey as String: "Syncliko"]
        try file.setResourceValues(values)
    }

    // MARK: Sending

    /// The file behind an alias or a symbolic link. Anything else is returned as it is.
    static func original(of url: URL) -> URL {
        (try? URL(resolvingAliasFileAt: url, options: [.withoutUI, .withoutMounting])) ?? url
    }

    /// Also true for what only looks like a file in Finder: apps, some documents.
    static func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }

    /// Zips a folder and says where the zip is. `started` gets the process that does the work, to be able to stop it.
    static func zip(_ folder: URL, started: (Process) -> Void) throws -> URL {
        try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
        let place = temporaryFolder.appending(path: "\(UUID().uuidString).zip", directoryHint: .notDirectory)
        // Not NSFileCoordinator, which can't be stopped and fails at links to folders. Nor ditto: its zips are broken if a file is
        // bigger than 4 GB.
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = folder.deletingLastPathComponent()
        // With "./" before it, or a name like "-x" or "@x" would mean something to tar. In the zip it's gone.
        tar.arguments = ["--format", "zip", "--no-mac-metadata", "--no-xattrs", "-s", #"|^\./||S"#,
                         "-cf", place.path(percentEncoded: false), "./" + folder.lastPathComponent]
        tar.environment = ["LC_ALL": "en_US.UTF-8"] // or the zip doesn't say that its names are in UTF-8
        tar.standardError = FileHandle.nullDevice
        do {
            try tar.run()
            started(tar)
            tar.waitUntilExit()
            guard tar.terminationStatus == 0 else { throw CocoaError(.fileReadUnknown) }
            return place
        } catch {
            try? FileManager.default.removeItem(at: place)
            throw error
        }
    }

    /// Moved or deleted, as opposed to being out of reach for some other reason.
    static func isGone(_ url: URL) -> Bool {
        var status = stat()
        return [ENOENT, ENOTDIR].contains(failure(at: url) { stat($0, &status) })
    }

    /// Whether macOS keeps Syncliko out of the folder the file is in. (File permissions give another error, EACCES.)
    static func isOffLimits(_ url: URL) -> Bool {
        failure(at: url) { path in
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            if descriptor >= 0 { close(descriptor) }
            return descriptor
        } == EPERM
    }

    /// The error number of a system call that returns -1 when it fails; 0 if it doesn't.
    private static func failure(at url: URL, _ call: (UnsafePointer<CChar>) -> Int32) -> Int32 {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return EINVAL }
            return call(path) < 0 ? errno : 0
        }
    }
}
