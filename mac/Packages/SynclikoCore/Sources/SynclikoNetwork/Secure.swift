import Foundation
import Network
import Security
import SwiftASN1

/// TLS 1.3 with a key of our own on both sides. The key is all that counts: no authorities, names or dates (§1).
///
/// Key exchange is the system's choice: X25519MLKEM768 first, then the classic curves. Security.framework has no way to order or
/// exclude groups.
enum Secure {
    /// `expected`: the device we call. Whether a caller is trusted is decided afterwards, from the statements.
    static func parameters(_ identity: NetworkIdentity, expected: DeviceKey? = nil, queue: DispatchQueue) throws -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        guard let local = sec_identity_create(identity.secIdentity) else { throw IdentityError.damaged }
        sec_protocol_options_set_local_identity(options, local)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(options, NetworkProtocol.alpn)
        // A resumed session skips the certificate.
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        sec_protocol_options_set_peer_authentication_required(options, true)
        sec_protocol_options_set_verify_block(options, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            guard let leaf = chain?.first, let spki = spki(of: leaf) else { return complete(false) }
            complete(expected == nil || DeviceKey(spki: spki) == expected)
        }, queue)

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        // Devices are called directly; a proxy for the web can't reach them.
        parameters.preferNoProxies = true
        return parameters
    }

    /// The public key as it stands in the certificate.
    static func spki(of certificate: SecCertificate) -> Data? {
        // Certificate { tbs { [0] version, serial, algorithm, issuer, validity, subject, spki, … }, … }
        guard let root = try? DER.parse([UInt8](SecCertificateCopyData(certificate) as Data)), let tbs = children(root).first else { return nil }
        let fields = children(tbs).drop { $0.identifier.tagClass == .contextSpecific }
        return fields.dropFirst(5).first.map { Data($0.encodedBytes) }
    }

    private static func children(_ node: ASN1Node) -> [ASN1Node] { if case .constructed(let nodes) = node.content { Array(nodes) } else { [] } }

    /// Who is at the other end of an open connection.
    static func peer(of connection: NWConnection) -> Data? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        let metadata = tls.securityProtocolMetadata
        guard let name = sec_protocol_metadata_copy_negotiated_protocol(metadata) else { return nil }
        defer { free(UnsafeMutableRawPointer(mutating: name)) }
        guard String(cString: name) == NetworkProtocol.alpn else { return nil }
        var leaf: SecCertificate?
        sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            if leaf == nil { leaf = sec_certificate_copy_ref(certificate).takeRetainedValue() }
        }
        return leaf.flatMap(spki)
    }
}

/// An open connection and who is at the other end.
struct Secured: Sendable {
    let connection: NWConnection
    let spki: Data
    let peer: DeviceKey

    var remote: NWEndpoint { connection.currentPath?.remoteEndpoint ?? connection.endpoint }
}

/// Waits until a connection is up and the peer has shown its key. All state is confined to the node's queue.
final class Handshake: @unchecked Sendable {
    private let connection: NWConnection
    private var done: (@Sendable (Secured?) -> Void)?

    /// `done` is called once, on `queue`, with nil if it came to nothing. Keep the handshake until then.
    init(_ connection: NWConnection, queue: DispatchQueue, done: @escaping @Sendable (Secured?) -> Void) {
        self.connection = connection
        self.done = done
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.finish(Secure.peer(of: connection).map { Secured(connection: connection, spki: $0, peer: DeviceKey(spki: $0)) })
            // Waiting is for a network that may come; the next call is ours to time.
            case .waiting, .failed, .cancelled: self?.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        // A peer that never completes TLS must not hold anything for ever.
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.finish(nil) }
    }

    func cancel() { finish(nil) }

    private func finish(_ result: Secured?) {
        guard let done else { return }
        self.done = nil
        connection.stateUpdateHandler = nil
        if result == nil { connection.cancel() }
        done(result)
    }
}

/// Where a device may be: an address, or what Bonjour found.
enum Place: Sendable, Hashable {
    case address(Endpoint)
    case service(NWEndpoint)

    var target: NWEndpoint? {
        switch self {
        case .address(let e): NWEndpoint.Port(rawValue: e.port).map { .hostPort(host: .init(e.host), port: $0) }
        case .service(let e): e
        }
    }
}

/// Calls all addresses of a device in one race, the likely ones first. Only the winner is used. Confined to the node's queue.
final class Race: @unchecked Sendable {
    private var running: [Int: Handshake] = [:]
    private var left: Int
    private let done: @Sendable ((Secured, Place)?) -> Void
    private var isOver = false

    init(_ places: [Place], queue: DispatchQueue, parameters: @escaping @Sendable () throws -> NWParameters, done: @escaping @Sendable ((Secured, Place)?) -> Void) {
        left = places.count
        self.done = done
        if places.isEmpty { queue.async { self.finish(nil) } }
        for (i, place) in places.enumerated() {
            // Held by its own timers until every one has fired.
            queue.asyncAfter(deadline: .now() + 0.2 * Double(i)) { [self] in
                guard !isOver else { return }
                guard let target = place.target, let parameters = try? parameters() else { return lost(i) }
                running[i] = Handshake(NWConnection(to: target, using: parameters), queue: queue) { [self] result in
                    if let result { finish((result, place)) } else { lost(i) }
                }
            }
        }
    }

    func cancel() { finish(nil) }

    private func lost(_ i: Int) {
        running[i] = nil
        left -= 1
        if left == 0 { finish(nil) }
    }

    private func finish(_ result: (Secured, Place)?) {
        guard !isOver else { return }
        isOver = true
        let others = running.values
        running = [:]
        for other in others { other.cancel() }
        done(result)
    }
}
