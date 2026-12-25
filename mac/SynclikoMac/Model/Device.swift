import Foundation
import SynclikoNetwork
import SynclikoTransport

/// A device that shares the clipboard with this Mac, as the app shows it. Whether it's connected over version 1 of the protocol (Syncliko 0.5 and
/// older) or as a member of this Mac's network is nothing the user has to know.
struct Device: Identifiable, Hashable {
    enum Kind { case phone, computer, server }

    /// The fingerprint of its certificate, or its key in the network.
    let id: String
    var name: String
    var kind = Kind.phone
    /// Unknown for members of the network.
    var addedAt: Date?
    var lastSeen: Date?
    /// The device that let it in, if that wasn't this Mac.
    var addedBy: String?

    var symbol: String {
        switch kind {
        case .phone: "smartphone"
        case .computer: "laptopcomputer"
        case .server: "server.rack"
        }
    }

    init(id: String, name: String, kind: Kind = .phone, addedAt: Date? = nil, lastSeen: Date? = nil, addedBy: String? = nil) {
        (self.id, self.name, self.kind, self.addedAt, self.lastSeen, self.addedBy) = (id, name, kind, addedAt, lastSeen, addedBy)
    }

    init(_ paired: PairedDevice) {
        self.init(id: paired.id, name: paired.name, kind: paired.platform == .android ? .phone : .computer, addedAt: paired.pairedAt, lastSeen: paired.lastSeen)
    }

    init(_ member: NetworkNode.Device) {
        self.init(id: member.key.description, name: member.name, kind: member.isLimited ? .server : Self.isPhone(member.os) ? .phone : .computer,
                  lastSeen: member.seen, addedBy: member.addedBy)
    }

    static func isPhone(_ os: String) -> Bool { ["android", "ios"].contains(os) }
}

/// A device with what it's doing now: online or not, and over which network.
struct DeviceState: Identifiable {
    enum Route { case wifi, tailscale }
    var id: String { device.id }
    let device: Device
    var online: Bool
    var route: Route?
    /// Syncing is paused on that device.
    var paused = false
    /// Switched off here: nothing goes there or comes from there. Nil if it can't be, over version 1.
    var isOff: Bool?
    /// Knows whom this Mac removed last.
    var isInformed = true

    /// Gets copies by itself right now.
    var isReceiving: Bool { online && !paused && isOff != true && device.kind != .server }

    var summary: String {
        if isOff == true { return String(localized: "Switched off on this Mac") }
        guard online else {
            // Phones close the connection while their screen is off and reconnect when it turns on. One that
            // hasn't been here for a day has some other reason.
            if let seen = device.lastSeen, device.kind != .phone || Date().timeIntervalSince(seen) > 24 * 3600 {
                return String(localized: "Last connected \(seen.formatted(.relative(presentation: .named)))")
            }
            return device.kind == .phone ? String(localized: "Connects when its screen is on") : String(localized: "Not connected")
        }
        if paused { return String(localized: "Syncing is paused on this device") }
        if device.kind == .server { return String(localized: "Connected · gets only what you send") }
        return connection
    }

    /// How it's connected.
    var connection: String {
        if route == .tailscale { return String(localized: "Connected · Tailscale") }
        // Computers may as well have a cable.
        return device.kind == .phone ? String(localized: "Connected · Wi-Fi") : String(localized: "Connected")
    }
}
