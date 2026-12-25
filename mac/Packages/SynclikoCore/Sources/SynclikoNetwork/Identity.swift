import CryptoKit
import Foundation
import IOKit
import Security
import SwiftASN1
import X509

/// The key this device is known by, and a self-signed certificate around it for TLS (§1).
public struct NetworkIdentity: Sendable {
    let signer: Signer
    let certificate: Data
    /// Never changes, and Security's objects may be used from any thread.
    nonisolated(unsafe) let secIdentity: SecIdentity

    public var key: DeviceKey { signer.key }

    init(privateKey: P384.Signing.PrivateKey, certificate: Data) throws {
        signer = Signer(privateKey)
        self.certificate = certificate
        guard let parsed = SecCertificateCreateWithData(nil, certificate as CFData) else { throw IdentityError.damaged }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(privateKey.x963Representation as CFData, attributes as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, parsed, key)
        else { throw IdentityError.damaged }
        secIdentity = identity
    }

    /// The certificate has a neutral name: anybody who connects can read it.
    public static func generate() throws -> NetworkIdentity {
        let key = P384.Signing.PrivateKey()
        let name = try DistinguishedName { CommonName("Syncliko") }
        let certificate = try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: .init(key.publicKey),
            notValidBefore: Date(timeIntervalSince1970: 1_767_225_600), // 2026-01-01; the date says nothing about the device
            notValidAfter: Date(timeIntervalSince1970: 3_345_062_400), // 2076-01-01
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA384,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth, .clientAuth])
            },
            issuerPrivateKey: .init(key)
        )
        var serializer = DER.Serializer()
        try serializer.serialize(certificate)
        return try NetworkIdentity(privateKey: key, certificate: Data(serializer.serializedBytes))
    }

    // MARK: - Keeping it

    private struct Saved: Codable {
        var key: Data
        var certificate: Data
        var machine: String?
    }

    /// For a store of the app's own. Whoever has these bytes is this device.
    public func exported() throws -> Data {
        try JSONEncoder().encode(Saved(key: signer.privateKey.rawRepresentation, certificate: certificate, machine: Self.machine))
    }

    /// nil if the key was made on another machine: it came with a copied disk or Migration Assistant. Two devices with one key would throw
    /// each other out for ever, so the copy needs a new one. Damaged data throws instead: a new key means pairing everything again.
    public init?(exported data: Data) throws {
        try self.init(exported: data, machine: Self.machine)
    }

    init?(exported data: Data, machine: String?) throws {
        guard let saved = try? JSONDecoder().decode(Saved.self, from: data), let key = try? P384.Signing.PrivateKey(rawRepresentation: saved.key) else {
            throw IdentityError.damaged
        }
        if let old = saved.machine, let machine, old != machine { return nil }
        try self.init(privateKey: key, certificate: saved.certificate)
    }

    /// Identifies this machine. Only the hash is ever stored.
    private static let machine: String? = {
        let device = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard device != 0 else { return nil }
        defer { IOObjectRelease(device) }
        let id = IORegistryEntryCreateCFProperty(device, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
        return id.map { Hash.of(Data("syncliko-machine".utf8), Data($0.utf8)).description }
    }()
}

public enum IdentityError: Error, Sendable, CustomStringConvertible {
    case damaged
    case keychain(OSStatus)

    public var description: String {
        switch self {
        case .damaged: "The key of this device is damaged"
        case .keychain(let status): "Keychain error \(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "")"
        }
    }
}

/// Stores the identity in the user's keychain as a generic password item, under a service name of its own: the key of v1 stays where it is.
public struct NetworkKeychainStore: Sendable {
    private let service: String
    private let account: String

    public init(service: String, account: String = "default") { (self.service, self.account) = (service, account) }

    public func loadOrCreate() throws -> NetworkIdentity {
        if let identity = try load() { return identity }
        let identity = try NetworkIdentity.generate()
        try save(identity)
        return identity
    }

    public func load() throws -> NetworkIdentity? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw IdentityError.keychain(status) }
        return try NetworkIdentity(exported: data)
    }

    public func save(_ identity: NetworkIdentity) throws {
        delete()
        let status = SecItemAdd(item.merging([
            kSecValueData: try identity.exported(),
            kSecAttrLabel: "Syncliko network identity",
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }

    public func delete() { SecItemDelete(item as CFDictionary) }

    private var item: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] }
}
