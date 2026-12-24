#if DEBUG
import AppKit
import IOKit.pwr_mgt
import SwiftUI
import SynclikoProtocol
import SynclikoTransport

/// Files: how they look, and the rules behind that.
extension Snapshot {
    static func renderFiles(_ model: AppModel, _ fold: PairedDevice, _ tablet: PairedDevice, _ history: [HistoryItem], _ suffix: String, dark: Bool) {
        let settings = CGSize(width: 500, height: 420), files = model.files
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-snapshot-files", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func item(_ name: String, _ direction: HistoryItem.Direction, _ state: FileItem.State, size: Int? = nil, bytes: Int = 0, ago: TimeInterval = 0, on device: PairedDevice? = nil, isGone: Bool = false) -> FileItem {
            let device = device ?? fold, url = folder.appending(path: name, directoryHint: state == .preparing ? .isDirectory : .notDirectory)
            if !isGone { try? Data().write(to: url) }
            return FileItem(id: name, name: name, direction: direction, deviceID: device.id, deviceName: device.name, url: url,
                            size: size, bytes: bytes, state: state, date: Date(timeIntervalSinceNow: -ago))
        }
        let moving = item("Holiday video.mov", .sent, .moving, size: 412_000_000, bytes: 187_000_000)
        let waiting = item("Contract, signed.pdf", .sent, .waiting, size: 2_400_000)
        let finished = item("IMG_2041.jpg", .received, .finished, ago: 5 * 60), gone = item("Boarding pass.pdf", .received, .finished, ago: 3 * 3600, isGone: true)
        let failed = item("Budget 2027.xlsx", .sent, .noSpace, ago: 26 * 3600)

        model.setPreview(devices: [fold, tablet], history: Array(history.prefix(3)))
        model.previewOnline = [fold.fingerprintHex]
        files.setPreview([moving, waiting, finished, gone, failed])
        render(MenuView(), model, "files-menu-\(suffix)", dark: dark)
        render(RecentSettings(), model, "files-settings-\(suffix)", dark: dark, size: settings)
        files.setPreview([item("Recording.m4a", .received, .moving, bytes: 3_300_000), finished, gone, failed])
        render(MenuView(), model, "files-hover-\(suffix)", dark: dark) { movePointer(to: CGPoint(x: 150, y: 288), in: $0) }
        render(MenuView(), model, "files-hover-failed-\(suffix)", dark: dark) { movePointer(to: CGPoint(x: 150, y: 370), in: $0) }

        model.previewOnline = []
        files.setPreview([item("Photos", .sent, .preparing), item("Слайды для встречи в пятницу, последняя версия (2).key", .sent, .waiting, size: 80_000_000, bytes: 12_000_000),
                          item("IMG_2042.jpg", .received, .waiting, size: 4_100_000, bytes: 900_000, on: tablet)]
            + (1...4).map { item("Scan \($0).pdf", .sent, .waiting, size: 300_000) })
        render(MenuView(), model, "files-offline-\(suffix)", dark: dark)
        files.setPreview([item("notes.txt", .sent, .offLimits), item("app.apk", .sent, .unsupported), item("Archive.zip", .received, .interrupted)])
        render(MenuView(), model, "files-problems-\(suffix)", dark: dark)
        files.setPreview([])
        render(RecentSettings(), model, "files-settings-none-\(suffix)", dark: dark, size: settings)

        model.previewOnline = [fold.fingerprintHex]
        let accessory = FileSender.accessory(FileSender.popup(model.fileTargets))
        render(Accessory(view: accessory).fixedSize(), model, "files-to-\(suffix)", dark: dark)
    }

    private struct Accessory: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    static func checkFiles(_ model: AppModel, _ fold: PairedDevice, _ tablet: PairedDevice) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncliko-snapshot-files", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lastDevice = UserDefaults.standard.string(forKey: "lastFileDevice")
        defer {
            UserDefaults.standard.set(lastDevice, forKey: "lastFileDevice")
            try? FileManager.default.removeItem(at: folder)
        }
        func write(_ name: String, _ text: String = "text") -> URL {
            let url = folder.appending(path: name)
            try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! Data(text.utf8).write(to: url)
            return url
        }
        checkSending(fold, write)
        checkZipping(fold, folder, write)
        checkAwake(fold, folder, write)
        checkTheList(fold, tablet, folder)
        checkManyFiles(model, fold, folder, write)
        checkNews(fold, tablet)
        checkKeeping(folder, write)
        checkPicking(model, fold, tablet, write)
    }

    /// Waits for work on other queues.
    private static func wait(_ seconds: TimeInterval = 5, until done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: seconds)
        while !done(), Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
    }

    private static func checkSending(_ device: PairedDevice, _ write: (String, String) -> URL) {
        let files = FileCenter(store: nil)
        var sent: [OutgoingFile] = [], cancelled: [String] = []
        files.onSend = { file, id in if id == device.id { sent.append(file) } }
        files.onCancel = { id, _ in cancelled.append(id) }

        let photo = write("й.jpg", "photo"), plain = write("noextension", ""), album = write("Album.v2/one.txt", "one").deletingLastPathComponent()
        let ids = files.send([photo, album, plain], to: device)
        check(files.items.map(\.state) == [.preparing, .preparing, .preparing] && files.items.map(\.id) == ids, "picked files are in the list at once")
        wait { sent.count == 3 }
        let byName = Dictionary(sent.map { ($0.name, $0) }) { a, _ in a }
        check(byName["й.jpg".precomposedStringWithCanonicalMapping].map { $0.name.unicodeScalars.count == 5 && $0.mime == "image/jpeg" && $0.url.lastPathComponent == photo.lastPathComponent && !$0.deleteWhenDone } == true,
              "a file goes as it is, with its name in composed form")
        check(byName["noextension"]?.mime == "application/octet-stream", "one of an unknown type too")
        let zip = byName["Album.v2.zip"]
        check(zip.map { $0.mime == "application/zip" && $0.deleteWhenDone && $0.url.path.hasPrefix(LocalFiles.temporaryFolder.path) } == true, "a folder goes as a zip, which is deleted afterwards")
        let listing = Process(), pipe = Pipe()
        listing.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        listing.arguments = ["-p", zip?.url.path ?? "", "Album.v2/one.txt"]
        listing.standardOutput = pipe
        listing.standardError = Pipe()
        try? listing.run()
        check(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "one", "with the folder in it")
        if let zip { try? FileManager.default.removeItem(at: zip.url) }

        let failed = files.items[0]
        files.changed(transfer(failed, .sending, .failed(.noSpace)), with: device)
        sent = []
        files.sendAgain(files.item(failed.id)!, to: device)
        wait { sent.count == 1 }
        check(sent.first.map { $0.id != failed.id && $0.url == failed.url } == true && files.item(failed.id) == nil, "sent again, a file gets a new id and only one row")

        sent = []
        let again = files.send([album], to: device)
        files.cancel([files.item(again[0])!])
        for _ in 0..<3 { settle() }
        let left = (try? FileManager.default.contentsOfDirectory(atPath: LocalFiles.temporaryFolder.path)) ?? []
        check(sent.isEmpty && files.item(again[0]) == nil && cancelled == again && !left.contains { $0.hasSuffix(".zip") }, "a folder cancelled while it's zipped isn't sent and leaves nothing behind")

        let secret = write("secret.txt", "")
        chmod(secret.path, 0)
        check(!LocalFiles.isOffLimits(secret) && !LocalFiles.isOffLimits(photo) && !LocalFiles.isGone(secret) && LocalFiles.isGone(secret.appending(path: "x")),
              "file permissions aren't taken for a refusal by macOS, or a file that can't be read for a deleted one")
    }

    /// The zips Syncliko is making or has made.
    private static var zips: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: LocalFiles.temporaryFolder.path)) ?? []).filter { $0.hasSuffix(".zip") }
    }

    /// A folder that takes a while to zip, but no space.
    private static func bigFolder(in folder: URL) -> URL {
        let big = folder.appending(path: "Big", directoryHint: .isDirectory), file = big.appending(path: "big.bin")
        try! FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try! FileHandle(forWritingTo: file)
        try! handle.truncate(atOffset: 20_000_000_000)
        try! handle.close()
        return big
    }

    private static func checkZipping(_ device: PairedDevice, _ folder: URL, _ write: (String, String) -> URL) {
        let files = FileCenter(store: nil), manager = FileManager.default
        var sent: [OutgoingFile] = []
        files.onSend = { file, _ in sent.append(file) }
        func link(_ name: String, to target: String, in folder: URL) { try! manager.createSymbolicLink(atPath: folder.appending(path: name).path, withDestinationPath: target) }

        // Names that mean something to tar, and links to a folder and to nothing.
        for name in ["-x", "@a|b&c\\d ⌘ 🎉"] {
            let odd = write("\(name)/Папка/й.txt", "text").deletingLastPathComponent().deletingLastPathComponent(), back = folder.appending(path: "unzipped")
            link("latest", to: "Папка", in: odd)
            link("here", to: "./", in: odd)
            link("nowhere", to: "missing", in: odd)
            sent = []
            files.send([odd], to: device)
            wait { !sent.isEmpty }
            let unzip = Process()
            unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unzip.arguments = ["-x", "-k", sent.first?.url.path ?? "", back.path]
            try? unzip.run()
            unzip.waitUntilExit()
            let copy = back.appending(path: name)
            func target(_ name: String) -> String? { try? manager.destinationOfSymbolicLink(atPath: copy.appending(path: name).path) }
            check(sent.first?.name == "\(name).zip" && (try? String(contentsOf: copy.appending(path: "latest/й.txt"), encoding: .utf8)) == "text"
                  && target("latest") == "Папка" && target("here") == "./" && target("nowhere") == "missing", "\(name): whatever a folder is called, it's in the zip with its links")
            if let zip = sent.first { try? manager.removeItem(at: zip.url) }
        }

        let small = write("Small/a.txt", "a").deletingLastPathComponent(), big = bigFolder(in: folder)
        sent = []
        let ids = files.send([big, big, small], to: device)
        wait { !zips.isEmpty }
        let start = Date()
        files.cancel(ids.prefix(2).compactMap(files.item))
        wait { !sent.isEmpty }
        check(sent.map(\.name) == ["Small.zip"] && zips.count == 1 && Date().timeIntervalSince(start) < 3, "cancelling a folder ends the work on it, and the next one goes on")
        if let zip = sent.first { try? manager.removeItem(at: zip.url) }

        let last = files.send([big, big], to: device)
        wait { !zips.isEmpty }
        files.stopZipping()
        wait { files.item(last[0])?.state == .notZipped }
        check(files.item(last[0])?.state == .notZipped && zips.isEmpty, "a zip that isn't finished is never sent, and nothing is left of it")
        for _ in 0..<10 { settle() }
        check(files.item(last[1])?.state == .preparing && zips.isEmpty, "when Syncliko quits, the next folder doesn't begin")
        files.cancel(files.unfinished)
        FileCenter.zipping.resume()

        chmod(small.path, 0)
        let secret = files.send([small], to: device)[0]
        wait { files.item(secret)?.state == .notZipped }
        chmod(small.path, 0o700)
        check(files.item(secret)?.state == .notZipped && zips.isEmpty, "nor one of a folder that can't be read")
    }

    /// Asks macOS whether Syncliko keeps the Mac awake.
    private static var isAwake: Bool {
        var all: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess, let all = all?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
        return all[getpid() as NSNumber]?.contains { $0["AssertName"] as? String == "Transferring files" } == true
    }

    private static func checkAwake(_ device: PairedDevice, _ folder: URL, _ write: (String, String) -> URL) {
        let files = FileCenter(store: nil), big = bigFolder(in: folder)
        wait { !isAwake }
        check(!isAwake, "with nothing to do, the Mac may sleep")
        let id = files.send([big], to: device)[0]
        wait(1) { isAwake }
        check(isAwake, "but not while a folder is being zipped")
        files.cancel([files.item(id)!])
        for _ in 0..<5 { settle() }
        files.changed(incoming("a", .moving), with: device)
        for _ in 0..<10 { settle() }
        check(isAwake, "or a file is moving")
        files.changed(incoming("a", .finished(nil)), with: device)
        for _ in 0..<5 { settle() }
        check(isAwake, "or the next one may be about to begin")
        wait { !isAwake }
        check(!isAwake, "after that it may")
        files.send([write("one.txt", "1")], to: device)
        wait(8) { !isAwake }
        check(files.items.first?.state == .waiting && !isAwake, "also if a file still waits for its device")
    }

    /// What a user who selects a whole photo library gets.
    private static func checkManyFiles(_ model: AppModel, _ device: PairedDevice, _ folder: URL, _ write: (String, String) -> URL) {
        let photo = write("photo.jpg", "photo")
        let saved = FileStore(url: folder.appending(path: "many.json")), files = FileCenter(store: saved)
        var sent = 0
        files.onSend = { file, _ in
            sent += 1
            files.changed(FileTransfer(id: file.id, name: file.name, mime: "", size: 5, direction: .sending), with: device)
        }
        func time(_ work: () -> Void) -> TimeInterval {
            let start = Date()
            work()
            return Date().timeIntervalSince(start)
        }
        let handover = time { files.send(Array(repeating: photo, count: 1000), to: device); wait(60) { sent == 1000 } }
        check(sent == 1000 && handover < 1.5, "a thousand files are handed over in a moment: \(handover.formatted()) s")
        settle()
        let later = FileCenter(store: saved)
        check(later.items.count == 1000 && later.items.allSatisfy(\.isUnsent), "and stay after a restart, to be sent again")

        model.files.setPreview(files.items)
        render(FilesSection(), model, "files-many", dark: false) { window in
            let first = model.files.items[0]
            let progress = time {
                for bytes in 1...20 {
                    model.files.changed(FileTransfer(id: first.id, name: "", mime: "", size: 100, bytes: bytes, direction: .sending), with: device)
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
                    window.contentView?.layoutSubtreeIfNeeded()
                }
            }
            check(progress < 2, "the open list keeps up with their progress: \(progress.formatted()) s for 20 reports")
        }
        model.files.setPreview([])
        let cancelling = time { files.cancel(files.unfinished) }
        settle()
        check(files.items.isEmpty && saved.load().isEmpty && cancelling < 0.5, "and are cancelled in a moment: \(cancelling.formatted()) s")
    }

    private static func turnOnScreen(_ device: PairedDevice) -> String { String(localized: "Waiting for \(device.name). Turn on its screen.") }

    private static func transfer(_ item: FileItem, _ direction: FileTransfer.Direction, _ state: FileTransfer.State, bytes: Int = 0) -> FileTransfer {
        FileTransfer(id: item.id, name: item.name, mime: "", size: 100, bytes: bytes, direction: direction, state: state)
    }

    private static func incoming(_ id: String, _ state: FileTransfer.State, bytes: Int = 0) -> FileTransfer {
        FileTransfer(id: id, name: "\(id).txt", mime: "", size: 100, bytes: bytes, direction: .receiving, state: state)
    }

    private static func checkTheList(_ fold: PairedDevice, _ tablet: PairedDevice, _ folder: URL) {
        let saved = FileStore(url: folder.appending(path: "files.json")), files = FileCenter(store: saved), place = folder.appending(path: "a.txt")
        for id in ["a", "b", "c", "d"] {
            files.changed(incoming(id, .finished(place)), with: fold)
            settle()
        }
        check(files.items.map(\.id) == ["d", "c", "b"] && files.items[0].url == place, "the three latest files stay, the newest first")
        files.changed(incoming("e", .moving), with: fold)
        files.changed(incoming("e", .waiting, bytes: 40), with: fold)
        files.changed(incoming("f", .moving, bytes: 7), with: tablet)
        check(files.items.map(\.id) == ["f", "e", "d", "c", "b"], "above them the unfinished ones, moving ones first")
        files.changed(incoming("e", .moving, bytes: 90), with: tablet)
        files.changed(FileTransfer(id: "e", name: "", mime: "", size: nil, direction: .sending, state: .failed(.failed)), with: fold)
        check(files.item("e")?.state == .waiting && files.item("e")?.bytes == 40, "a device can't change the row of another one")
        files.changed(FileTransfer(id: "x", name: "", mime: "", size: nil, direction: .sending, state: .moving), with: fold)
        check(files.item("x") == nil, "news about a sent file that isn't in the list any more is ignored")

        settle()
        let restarted = FileCenter(store: saved)
        check(restarted.items.map(\.id) == ["f", "e", "d"] && restarted.items.map(\.state) == [.interrupted, .interrupted, .finished] && restarted.items[2].url == place,
              "after a restart the list is still there, with the unfinished ones interrupted")
        restarted.changed(incoming("e", .moving, bytes: 1), with: fold)
        check(restarted.item("e")?.state == .moving, "and one that is offered again goes on in its row")

        // The phone was away when Syncliko quit.
        let queue = (1...20).map { FileItem(id: "s\($0)", name: "\($0).jpg", direction: .sent, deviceID: tablet.id, deviceName: tablet.name, url: place, state: .waiting) }
        saved.save(queue + files.items)
        var withdrawn = Notifier.shared.withdrawn.count
        func withdrawals() -> [PairedDevice.ID] {
            defer { withdrawn = Notifier.shared.withdrawn.count }
            return Array(Notifier.shared.withdrawn.dropFirst(withdrawn))
        }
        let unsent = FileCenter(store: saved)
        settle()
        check(unsent.items.filter(\.isUnsent).count == 20 && saved.load() == unsent.items, "files that weren't sent stay in the list, however many")
        check(withdrawals() == [tablet.id], "and no notification asks to turn on the phone for them")
        for id in ["h", "i", "j", "k"] { unsent.changed(incoming(id, .finished(place)), with: fold) }
        check(unsent.items.filter(\.isUnsent).count == 20 && unsent.items.count == 23, "next to the latest three others")
        unsent.remove(unsent.items)
        settle()
        check(unsent.items.isEmpty && saved.load().isEmpty, "until they are removed")

        let two = unsent.send([place, place], to: tablet)
        unsent.cancel([unsent.item(two[0])!])
        check(withdrawals().isEmpty, "while a file waits for a device, so does the notification")
        unsent.cancel([unsent.item(two[1])!])
        check(withdrawals() == [tablet.id], "with the last one cancelled it's gone")
        unsent.send([place], to: tablet)
        unsent.keepOnly([fold])
        check(withdrawals() == [tablet.id], "and when the device is removed")
        let old = unsent.send([place], to: tablet)[0]
        unsent.changed(transfer(unsent.item(old)!, .sending, .failed(.unsupported)), with: tablet)
        check(withdrawals() == [tablet.id], "and when a file fails without ever moving")

        files.keepOnly([fold])
        check(files.items.map(\.id) == ["e", "d", "c", "b"], "removing a device drops its unfinished files")
        files.keepOnly([tablet])
        check(files.items.map(\.id) == ["d", "c", "b"], "and only those")

        files.changed(incoming("g", .moving), with: fold)
        files.cancel([files.item("g")!])
        files.changed(incoming("g", .moving, bytes: 50), with: fold)
        check(files.item("g") == nil, "a cancelled file doesn't come back with late news")
        files.changed(incoming("g", .finished(place)), with: fold)
        check(files.item("g")?.state == .finished, "unless it turns out to have arrived already")

        var item = files.item("g")!
        func caption(_ state: FileItem.State, online: Bool = true, isNext: Bool = true, paused: Bool = false, pausedThere: Bool = false) -> String {
            item.state = state
            return item.caption(device: DeviceState(device: fold, online: online, route: nil, paused: pausedThere), isNext: isNext, isPaused: paused, now: Date())
        }
        item.size = 80_000_000
        item.bytes = 12_345_678
        let total = ByteCountFormatter.string(fromByteCount: 80_000_000, countStyle: .file), some = 12.3.formatted()
        check(caption(.moving).hasSuffix(String(localized: "\(some) of \(total)")), "progress names the unit once: \(caption(.moving))")
        check(caption(.waiting, online: false, paused: true) == turnOnScreen(fold) && caption(.waiting, paused: true, pausedThere: true) == String(localized: "Queued"),
              "a file that has begun waits for its device, not for the end of a pause")
        item.bytes = 0
        check(caption(.waiting, paused: true) == String(localized: "Waits until you resume syncing")
              && caption(.waiting, pausedThere: true) == String(localized: "Waits: syncing is paused on \(fold.name)"), "a new one says which side is paused")
        check(caption(.waiting, online: false, paused: true) == String(localized: "Waits until you resume syncing"), "and doesn't ask for the phone's screen as long as that wouldn't help")
        check(caption(.waiting, online: false, isNext: false, paused: true) == String(localized: "Queued"), "the files behind it are just queued")
    }

    private static func checkNews(_ fold: PairedDevice, _ tablet: PairedDevice) {
        let files = FileCenter(store: nil), notifier = Notifier.shared, place = URL(fileURLWithPath: "/tmp/a.txt")
        var seen = notifier.skipped.count
        func told() -> [[String]] {
            for _ in 0..<4 { settle() }
            defer { seen = notifier.skipped.count }
            return notifier.skipped.dropFirst(seen).map { [$0.title, $0.body] }.sorted { $0[0] < $1[0] }
        }
        files.changed(incoming("a", .moving), with: fold)
        files.changed(incoming("a", .finished(place)), with: fold)
        files.changed(incoming("b", .moving), with: fold)
        check(told().isEmpty, "while more files are coming, nothing is announced")
        files.changed(incoming("b", .finished(place)), with: fold)
        files.changed(incoming("c", .finished(place)), with: tablet)
        let received = told()
        check(received == [["c.txt", String(localized: "Received from \(tablet.name)")], [String(localized: "\(2) files"), String(localized: "Received from \(fold.name)")]]
              || received == [[String(localized: "\(2) files"), String(localized: "Received from \(fold.name)")], ["c.txt", String(localized: "Received from \(tablet.name)")]],
              "then one notification for each device")
        check(notifier.skipped.suffix(2).map { ($0.userInfo["paths"] as? [String])?.count }.compactMap(\.self).sorted() == [1, 2], "which knows where the files are")
        files.changed(incoming("d", .failed(.cancelled)), with: fold)
        files.changed(incoming("e", .failed(.noSpace)), with: fold)
        files.changed(incoming("f", .failed(.noSpace)), with: fold)
        files.changed(incoming("g", .moving), with: fold)
        check(told() == [[String(localized: "\(2) files"), String(localized: "Not enough space on this Mac")]], "failures are told at once, but not a cancel")
        let missing = files.send([URL(fileURLWithPath: "/tmp/syncliko-nothing-here")], to: fold)
        settle()
        files.changed(FileTransfer(id: missing[0], name: "", mime: "", size: nil, direction: .sending, state: .failed(.unreadable)), with: fold)
        check(told() == [["syncliko-nothing-here", String(localized: "Couldn’t read the file")]] && files.gone == [missing[0]], "a file that isn't there shows as deleted")
        let many = files.send(Array(repeating: URL(fileURLWithPath: "/tmp/syncliko-nothing-here"), count: 20), to: fold)
        settle()
        for id in many { files.changed(FileTransfer(id: id, name: "", mime: "", size: nil, direction: .sending, state: .failed(.unreadable)), with: fold) }
        check(told() == [[String(localized: "\(20) files"), String(localized: "Couldn’t read the file")]] && many.allSatisfy { files.item($0)?.state == .unreadable },
              "all files that fail are counted and stay in the list")

        let now = Date()
        check(!AppDelegate.showsSettings(calledAt: now.addingTimeInterval(-0.5), now: now) && AppDelegate.showsSettings(calledAt: now.addingTimeInterval(-10), now: now),
              "a click on a notification or in Finder doesn't open Settings")
    }

    private static func checkKeeping(_ folder: URL, _ write: (String, String) -> URL) {
        let downloads = folder.appending(path: "Downloads", directoryHint: .isDirectory)
        func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: downloads.path)) ?? []).sorted() }
        for (name, text) in [("a.txt", "1"), ("a.txt", "2"), ("a.txt", "3"), ("b", "4"), ("b", "5"), (".c.tar.gz", "6")] {
            _ = try? LocalFiles.move(write("incoming", text), to: downloads, as: name)
        }
        check(names() == [".c.tar.gz", "a 2.txt", "a 3.txt", "a.txt", "b", "b 2"] && (try? String(contentsOf: downloads.appending(path: "a.txt"), encoding: .utf8)) == "1",
              "a taken name gets a number and nothing is overwritten")

        UserDefaults.standard.register(defaults: ["SynclikoReceiveFolder": downloads.path])
        let offer = FileOffer(id: "1", name: "tool.command", mime: "", size: 4)
        let kept = try? LocalFiles.keep(write("incoming", "#!/bin/sh"), offer)
        let quarantine = (try? kept?.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties
        check(kept == downloads.appending(path: "tool.command") && quarantine?["LSQuarantineAgentName"] as? String == "Syncliko", "a received file is in Downloads and marked as downloaded")
        chmod(downloads.path, 0o500)
        let elsewhere = try? LocalFiles.keep(write("incoming", "x"), offer)
        chmod(downloads.path, 0o700)
        check(elsewhere?.deletingLastPathComponent().lastPathComponent == "Received", "without access to Downloads it's kept in Syncliko's own folder")
        try? FileManager.default.removeItem(at: downloads)
        try? FileManager.default.createSymbolicLink(at: downloads, withDestinationURL: folder.appending(path: "unplugged"))
        let unplugged = try? LocalFiles.keep(write("incoming", "y"), offer)
        check(unplugged?.deletingLastPathComponent().lastPathComponent == "Received", "also if Downloads is a link to a disk that isn't there")
        for file in [elsewhere, unplugged].compactMap(\.self) {
            try? FileManager.default.removeItem(at: file)
            rmdir(file.deletingLastPathComponent().path) // only if it's empty
        }
    }

    private static func checkPicking(_ model: AppModel, _ fold: PairedDevice, _ tablet: PairedDevice, _ write: (String, String) -> URL) {
        let sender = FileSender.shared, photo = write("photo.jpg", "photo")
        sender.attach(model)
        model.setPreview(devices: [fold, tablet])
        model.previewOnline = [fold.fingerprintHex]
        check(model.fileTargets.map(\.id) == [fold.id, tablet.id], "connected devices come first")
        model.files.send([photo], to: tablet)
        check(model.fileTargets.map(\.id) == [tablet.id, fold.id], "the last used one before them")
        let menu = FileSender.menu(model.fileTargets, for: [photo], target: nil, action: nil).items
        check(menu.map(\.title) == [String(localized: "Send “\("photo.jpg")” to"), tablet.name, fold.name] && menu[2].subtitle == String(localized: "Connected · Wi-Fi")
              && menu[1].representedObject as? PairedDevice == tablet, "the menu shows the devices with their state")
        check(FileSender.popup(model.fileTargets).selectedItem?.title == tablet.name, "and so does the open panel, with the first one selected")

        // As Finder calls it: the method's name comes from Info.plist.
        model.setPreview(devices: [fold])
        model.files.setPreview([])
        let service = (Bundle.main.object(forInfoDictionaryKey: "NSServices") as? [[String: Any]])?.first
        check(sender.responds(to: NSSelectorFromString("\(service?["NSMessage"] ?? ""):userData:error:")), "the service in Info.plist exists")
        let pasteboard = NSPasteboard(name: .init("syncliko-snapshot-service"))
        pasteboard.clearContents()
        pasteboard.writeObjects([photo as NSURL, photo.deletingLastPathComponent().appending(path: "й.jpg") as NSURL])
        var error: NSString = ""
        sender.sendFiles(pasteboard, userData: "", error: &error)
        check(model.files.items.map(\.name).count == 2 && model.files.items.allSatisfy { $0.deviceID == fold.id }, "with one device, files from Finder go there without a question")

        model.files.setPreview([])
        // The way a drag comes: through the window. (The menu bar icon isn't there yet while snapshots are taken.)
        let drag = Drag(draggingPasteboard: pasteboard), bar = NSWindow(), window = bar as AnyObject
        bar.isReleasedWhenClosed = false
        bar.delegate = FileDrop.shared
        check(window.draggingEntered?(drag) == .copy && window.prepareForDragOperation?(drag) == true
              && window.performDragOperation?(drag) == true && model.files.items.isEmpty, "a drop is taken, and dealt with after the drag")
        settle()
        check(model.files.items.count == 2, "it sends the files")

        let told = Notifier.shared.skipped.count
        for _ in 0..<9 { settle() }
        check(Notifier.shared.skipped.count == told, "files for a connected device need no notice")
        model.previewOnline = []
        sender.send([photo])
        wait { Notifier.shared.skipped.count > told }
        check(Notifier.shared.skipped.dropFirst(told).map { [$0.title, $0.body] } == [["photo.jpg", turnOnScreen(fold)]], "for one that isn't, the user is told to wake it")
        for (online, reason) in [(true, "for a connected one, that syncing is paused"), (false, "and only that if both keep them waiting")] {
            model.previewOnline = online ? [fold.fingerprintHex] : []
            model.isPaused = true
            let told = Notifier.shared.skipped.count
            sender.send([photo])
            wait { Notifier.shared.skipped.count > told }
            check(Notifier.shared.skipped.dropFirst(told).map(\.body) == [String(localized: "Waits until you resume syncing")], reason)
            model.isPaused = false
        }
        model.setPreview(devices: [])
        check(window.draggingEntered?(drag) == [], "without a device nothing can be dropped")
        pasteboard.releaseGlobally()
        model.files.setPreview([])
    }

    private final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        @MainActor init(draggingPasteboard: NSPasteboard) { self.draggingPasteboard = draggingPasteboard }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { [.copy, .link] }
        var draggingLocation: NSPoint { .zero }
        var draggedImageLocation: NSPoint { .zero }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 0
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }
}
#endif
