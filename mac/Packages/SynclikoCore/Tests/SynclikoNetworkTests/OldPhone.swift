import Foundation
import SynclikoProtocol
import SynclikoTransport

/// A phone with Syncliko 0.5. In a file of its own: both versions of the protocol have a `Message`, a `Hello` and so on.
final class OldPhone: Sendable {
    private let name: String
    private let client: SyncClient
    private let clips = EventLog<String>()

    init(_ name: String) throws {
        self.name = name
        client = SyncClient(identity: try .generate(commonName: name), hello: Hello(deviceId: name, deviceName: name, platform: .android, appVersion: "0.5"))
    }

    /// With the old code, on this very computer.
    func pair(_ code: String) throws {
        guard let invite = URL(string: code).flatMap({ PairingInvite(url: $0) }) else { throw Missing(description: "no old code: \(code)") }
        try client.connect(host: "127.0.0.1", port: UInt16(invite.port), serverFingerprint: invite.fingerprint, mode: .pairing(token: invite.token)) { [clips] event in
            guard case .clip(let clip) = event else { return }
            Task { await clips.add(clip.text ?? clip.header.mime) }
        }
    }

    func copy(_ text: String) { client.send(.text(text, origin: name)) }
    func gets(_ text: String) async throws { try await clips.wait("clip \(text)") { $0 == text ? () : nil } }
    func next() async throws -> String { try await clips.wait("a clip") { $0 } }
    func stop() { client.close() }
}
