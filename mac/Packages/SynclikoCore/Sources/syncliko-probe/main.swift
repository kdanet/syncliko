// syncliko-probe — a stand-in for the Android client (and a tiny server) for manual testing.
//
//   syncliko-probe serve [--port N]       run a server that auto-accepts pairing, prints the invite URL
//   syncliko-probe pair "<syncliko://…>"  pair with a Mac and stay connected
//   syncliko-probe connect                reconnect to the last paired Mac
//
// While connected, every line typed on stdin is sent as a text clip; received clips are printed.
// A line like "@60 text" is sent as if it was copied 60 seconds ago, to test which of two copies wins.
// A line like "/file ~/photo.jpg" sends a file; received ones are saved in ~/.syncliko-probe/received.
// With --old it behaves like Syncliko before 0.5, which knows nothing about files.

import CryptoKit
import Foundation
import Synchronization
import SynclikoProtocol
import SynclikoTransport
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)
let stateDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".syncliko-probe")
try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

func log(_ s: String) {
    let t = Date().formatted(.dateTime.hour().minute().second().secondFraction(.fractional(3)))
    FileHandle.standardError.write(Data("[\(t)] \(s)\n".utf8))
}

func loadIdentity(_ name: String) throws -> TLSIdentity {
    let keyURL = stateDir.appendingPathComponent("\(name).key"), certURL = stateDir.appendingPathComponent("\(name).der")
    if let key = try? Data(contentsOf: keyURL), let cert = try? Data(contentsOf: certURL) {
        return TLSIdentity(privateKey: try P256.Signing.PrivateKey(rawRepresentation: key), certificateDER: cert)
    }
    let identity = try TLSIdentity.generate(commonName: "syncliko-probe \(name)")
    try identity.privateKey.rawRepresentation.write(to: keyURL)
    try identity.certificateDER.write(to: certURL)
    // PEM copies for openssl interop tests.
    try identity.privateKey.pemRepresentation.write(to: stateDir.appendingPathComponent("\(name).key.pem"), atomically: true, encoding: .utf8)
    let pem = "-----BEGIN CERTIFICATE-----\n" + identity.certificateDER.base64EncodedString(options: .lineLength64Characters) + "\n-----END CERTIFICATE-----\n"
    try pem.write(to: stateDir.appendingPathComponent("\(name).crt.pem"), atomically: true, encoding: .utf8)
    return identity
}

func readStdinLines(_ body: @escaping @Sendable (String) -> Void) {
    Thread.detachNewThread {
        while let line = readLine() { body(line) }
    }
}

func describe(_ clip: Clip) -> String {
    switch clip.kind {
    case .image: "image \(clip.header.mime) \(clip.content.count) bytes"
    default: "\(clip.kind.rawValue): \(clip.text ?? "?")"
    }
}

/// Saves received files in `received`, as "name 2.ext" if the name is taken.
func store(_ temporary: URL, _ offer: FileOffer) throws -> URL {
    let folder = stateDir.appendingPathComponent("received")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = offer.name as NSString
    var place = folder.appendingPathComponent(offer.name), number = 2
    while true {
        do {
            try FileManager.default.moveItem(at: temporary, to: place)
            return place
        } catch CocoaError.fileWriteFileExists {
            let numbered = "\(name.deletingPathExtension) \(number)"
            place = folder.appendingPathComponent(name.pathExtension.isEmpty ? numbered : "\(numbered).\(name.pathExtension)")
            number += 1
        }
    }
}

func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    var digest = SHA256()
    while try autoreleasepool(invoking: {
        guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
        digest.update(data: data)
        return true
    }) {}
    return Data(digest.finalize()).hexString
}

/// Files we send, by id, and what was last said about each transfer.
let sentFiles = Mutex<[String: URL]>([:]), mentions = Mutex<[String: (state: FileTransfer.State, at: Date)]>([:])

/// The file named in a line like "/file ~/photo.jpg"; nil for lines that are clips.
func fileURL(_ line: String) -> URL? {
    guard files != nil, line.hasPrefix("/file ") else { return nil }
    return URL(fileURLWithPath: (line.dropFirst(6).trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath)
}

func outgoingFile(_ url: URL) -> OutgoingFile {
    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    let file = OutgoingFile(name: url.lastPathComponent, mime: mime, url: url)
    sentFiles.withLock { $0[file.id] = url }
    return file
}

/// One line when a transfer starts, waits or ends, and one every 2 seconds while it moves.
func report(_ transfer: FileTransfer) {
    let isNews = mentions.withLock {
        if let last = $0[transfer.id], last.state == transfer.state, transfer.state != .moving || Date().timeIntervalSince(last.at) < 2 { return false }
        $0[transfer.id] = (transfer.state, Date())
        return true
    }
    guard isNews else { return }
    let isSending = transfer.direction == .sending, name = "\(isSending ? "→" : "←") file \(transfer.name)"
    switch transfer.state {
    case .waiting:
        log("\(name): waiting")
    case .moving:
        log("\(name): \(transfer.bytes) of \(transfer.size.map(String.init) ?? "?") bytes")
    case .finished(let place):
        let source = sentFiles.withLock { $0[transfer.id] }
        // Reading a big file again takes a moment, and this is the connection's queue.
        DispatchQueue.global().async {
            let hash = (place ?? source).flatMap { try? sha256(of: $0) } ?? "?"
            log("\(name): \(isSending ? "sent" : "received"), \(transfer.bytes) bytes, sha256 \(hash)\(place.map { ", saved as \($0.path)" } ?? "")")
        }
    case .failed(let failure):
        log("\(name): failed, \(failure)")
    }
}

var args = Array(CommandLine.arguments.dropFirst())
let isOld = args.contains("--old")
args.removeAll { $0 == "--old" }
let files = isOld ? nil : FileHandling(folder: stateDir.appendingPathComponent("partial"), store: store)
let deviceId = "probe-\(ProcessInfo.processInfo.environment["SYNCLIKO_PROBE_NAME"] ?? Host.current().localizedName ?? "host")"

switch args.first {
case "serve":
    let identity = try loadIdentity("server")
    let port = args.firstIndex(of: "--port").map { UInt16(args[$0 + 1])! } ?? SynclikoProtocol.defaultPort
    let hello = Hello(deviceId: deviceId, deviceName: "Probe Server", platform: .macos, appVersion: "probe")
    nonisolated(unsafe) var serverRef: SyncServer?
    let phones = Mutex<Set<Data>>([])
    let server = SyncServer(configuration: .init(identity: identity, hello: hello, preferredPort: port, bonjourName: "Syncliko Probe", files: files)) { event in
        switch event {
        case .listening(let p):
            let token = serverRef!.openPairingWindow(duration: 3600)
            let hosts = NetworkInterfaces.endpoints(port: p).map(\.host) + ["127.0.0.1"]
            let invite = PairingInvite(deviceId: deviceId, deviceName: "Probe Server", fingerprint: identity.fingerprint, token: token, port: Int(p), hosts: hosts)
            log("listening on \(p), fingerprint \(identity.fingerprint.hexString)")
            print(invite.url.absoluteString)
        case .pairingRequested(let c):
            log("pairing request from \(c.request.deviceName) — auto-accepting")
            serverRef?.resolvePairing(c.id, accept: true)
        case .clipReceived(let clip, let peer): log("← \(peer.hello.deviceName): \(describe(clip))")
        case .file(let transfer, _): report(transfer)
        case .peerConnected(let peer):
            phones.withLock { _ = $0.insert(peer.fingerprint) }
            log("\(event)")
        default: log("\(event)")
        }
    }
    serverRef = server
    server.start(trustedFingerprints: [])
    readStdinLines { line in
        guard let url = fileURL(line) else { return server.broadcast(Clip.text(line, origin: deviceId)) }
        for phone in phones.withLock({ $0 }) { server.sendFile(outgoingFile(url), to: phone) }
    }
    dispatchMain()

case "pair", "connect":
    let identity = try loadIdentity("client")
    let inviteURL = stateDir.appendingPathComponent("invite.txt")
    let urlString = args.first == "pair" ? args[1] : try String(contentsOf: inviteURL, encoding: .utf8)
    guard let invite = PairingInvite(url: URL(string: urlString)!) else { fatalError("bad invite URL") }
    try urlString.write(to: inviteURL, atomically: true, encoding: .utf8)
    let host = args.firstIndex(of: "--host").map { args[$0 + 1] } ?? invite.hosts.first ?? "127.0.0.1"
    let hello = Hello(deviceId: deviceId, deviceName: ProcessInfo.processInfo.environment["SYNCLIKO_PROBE_NAME"] ?? "Probe Phone", platform: .android, appVersion: "probe")
    let client = SyncClient(identity: identity, hello: hello, files: files, onFile: report)
    let mode: SyncClient.Mode = args.first == "pair" ? .pairing(token: invite.token) : .normal
    log("connecting to \(host):\(invite.port)")
    let started = Date()
    try client.connect(host: host, port: UInt16(invite.port), serverFingerprint: invite.fingerprint, mode: mode) { event in
        switch event {
        case .secured: log("TLS up in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        case .clip(let clip):
            let latency = Int(Date().timeIntervalSince(clip.createdAt) * 1000)
            log("← \(describe(clip)) (\(latency) ms after copy)")
        case .closed(let reason):
            log("closed: \(reason ?? "-")")
            exit(1)
        default: log("\(event)")
        }
    }
    readStdinLines { line in
        if let url = fileURL(line) { return client.sendFile(outgoingFile(url)) }
        var clip = Clip.text(line, origin: deviceId)
        if line.hasPrefix("@"), let space = line.firstIndex(of: " "), let age = Int64(line[line.index(after: line.startIndex)..<space]) {
            clip = Clip.text(String(line[line.index(after: space)...]), origin: deviceId)
            clip.header.createdAt -= age * 1000
        }
        client.send(clip)
    }
    dispatchMain()

default:
    print("usage: syncliko-probe serve [--port N] | pair <url> [--host H] | connect [--host H]   (--old: like 0.4, without files)")
    exit(2)
}
