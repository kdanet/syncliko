import CryptoKit
import Foundation
import IOKit

/// Notices that Syncliko's data was copied from another Mac. Migration Assistant brings over the settings and the
/// Keychain, and with them the id and the key phones know the old Mac by. Two Macs that share those would take each
/// other's connections, so the new one starts over: a new id and key, and no devices.
struct MacCheck {
    private static let key = "deviceIdMac"
    /// A hash, because the hardware's id is nobody's business, not even in a settings file.
    private let current: String?
    private let stored: String?

    init() {
        current = Self.hardwareId.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
        stored = UserDefaults.standard.string(forKey: Self.key)
    }

    var isAnotherOne: Bool { Self.isAnotherOne(stored: stored, current: current) }

    /// With either one unknown there is nothing to go by: versions before 0.5 stored nothing.
    static func isAnotherOne(stored: String?, current: String?) -> Bool {
        guard let stored, let current else { return false }
        return stored != current
    }

    /// From now on the data is this Mac's.
    func remember() {
        if isAnotherOne { Self.startedOver = true }
        if let current, current != stored { UserDefaults.standard.set(current, forKey: Self.key) }
    }

    /// Set until a phone is paired, so the notice about it survives a restart.
    static var startedOver: Bool {
        get { UserDefaults.standard.bool(forKey: "startedOver") }
        set { UserDefaults.standard.set(newValue ? true : nil, forKey: "startedOver") }
    }

    private static var hardwareId: String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
    }
}
