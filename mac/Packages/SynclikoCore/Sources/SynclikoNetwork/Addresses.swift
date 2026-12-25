import Darwin
import Foundation
import Network

enum Addresses {
    /// Addresses other devices may reach this one at, those of the local network first. No link-local ones (their scope means nothing
    /// elsewhere). Physical interfaces and overlays such as Tailscale; not the bridges of virtual machines, which repeat on every machine.
    static func own() -> [String] {
        var found: [(String, NetworkAddress)] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            let flags = Int32(entry.ifa_flags)
            guard let address = entry.ifa_addr, flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)),
                  getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let host = String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard let parsed = NetworkAddress(host), !parsed.isLinkLocal, parsed.isOverlay || String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            found.append((host, parsed))
        }
        var seen: Set<String> = []
        func rank(_ a: NetworkAddress) -> Int { (a.isOverlay ? 2 : 0) + (a.isIPv6 ? 1 : 0) }
        // Stable, so that the list doesn't look changed when it isn't.
        return found.enumerated().sorted { (rank($0.element.1), $0.offset) < (rank($1.element.1), $1.offset) }.map(\.element.0).filter { seen.insert($0).inserted }
    }

    static func endpoint(_ host: String, _ port: UInt16) -> Endpoint {
        Endpoint(host: host, kind: NetworkAddress(host)?.isOverlay == true ? "overlay" : "lan", port: port)
    }

    /// The address a connection ended up with. nil for one that only means something on this machine.
    static func endpoint(of remote: NWEndpoint) -> Endpoint? {
        guard case .hostPort(let host, let port) = remote else { return nil }
        let text = "\(host)"
        guard let address = NetworkAddress(text) else { return endpoint(text, port.rawValue) }
        return address.isLinkLocal ? nil : endpoint(address.text, port.rawValue)
    }

    static func isOverlay(_ remote: NWEndpoint) -> Bool { endpoint(of: remote)?.kind == "overlay" }
}

struct NetworkAddress {
    private let bytes: [UInt8]
    let text: String

    init?(_ host: String) {
        // "fe80::1%en0"
        let bare = String(host.prefix { $0 != "%" })
        if let v4 = IPv4Address(bare) {
            (bytes, text) = ([UInt8](v4.rawValue), "\(v4)")
        } else if let v6 = IPv6Address(bare) {
            // A listener for both kinds sees IPv4 callers as ::ffff:100.101.1.2.
            if let v4 = v6.asIPv4 { (bytes, text) = ([UInt8](v4.rawValue), "\(v4)") } else { (bytes, text) = ([UInt8](v6.rawValue), bare) }
        } else { return nil }
    }

    var isIPv6: Bool { bytes.count == 16 }
    var isLinkLocal: Bool { isIPv6 ? bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80 : bytes[0] == 169 && bytes[1] == 254 }
    /// 100.64.0.0/10, or fc00::/7.
    var isOverlay: Bool { isIPv6 ? bytes[0] & 0xFE == 0xFC : bytes[0] == 100 && bytes[1] & 0xC0 == 64 }
}
