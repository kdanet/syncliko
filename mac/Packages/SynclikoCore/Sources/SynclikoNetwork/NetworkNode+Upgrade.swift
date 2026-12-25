import Foundation

/// Two devices that were paired over version 1 go on here without a new pairing: they tell each other their keys over that connection.
extension NetworkNode {
    /// What the other device has to know for `expect` or `admit`: this device's public key, as SubjectPublicKeyInfo.
    public nonisolated var publicKey: Data { signer.spki }

    /// The computer's side: lets a device in that proved itself over version 1, as a full one. Returns the network it is in then: one that this
    /// device may add to, or else a new one. Nothing changes if it's in already.
    ///
    /// Throws `wasRemoved` for a device that this network knows and that is out: only a person may let it back in, with `again`.
    public func admit(_ publicKey: Data, name: String, os: String, again: Bool = false) throws(Failure) -> Hash {
        let other = DeviceKey(spki: publicKey)
        guard PublicKey.isUsable(publicKey), other != key else { throw .notAllowed }
        if !networks.contains(where: { $0.role(key) == .full }) {
            guard let network = try? DeviceNetwork(startedBy: signer, name: myName, os: configuration.os) else { throw .notAllowed }
            networks.append(network)
        }
        let i = networks.firstIndex { $0.role(key) == .full }!
        let net = networks[i].id
        // A person has just added it again, so it's no longer switched off either.
        if again, isOff(other) { setDevice(other, on: true) }
        if networks[i].role(other) != nil { return net }
        if networks[i].knows(other), !again { throw .wasRemoved }
        var network = networks[i]
        let id = try change { try network.add(signer, spki: publicKey, role: .full, name: cleanName(name), os: cleanName(os)) }
        networks[i] = network
        (known[other, default: .init()].name, known[other, default: .init()].os) = (cleanName(name), cleanName(os))
        save()
        spread(net, [id])
        changed()
        return net
    }

    /// The phone's side: `publicKey` said that it let this device into `net`. Calls it at these addresses for the statements, as after a pairing
    /// that was cut short.
    public func expect(_ net: Hash, from publicKey: Data, name: String, hosts: [String], port: UInt16) {
        let other = DeviceKey(spki: publicKey)
        guard other != key, port != 0 else { return }
        for host in hosts.reversed() where !host.isEmpty && host.utf8.count < 256 { remember(Addresses.endpoint(host, port), of: other) }
        if role(net, key) == nil {
            if known[other, default: .init()].name.isEmpty { known[other]!.name = cleanName(name) }
            known[other]!.promised = net.description
            if network(net) == nil { networks.append(DeviceNetwork(id: net)) }
        }
        if dials[other]?.isBusy != true { dials[other] = nil }
        save()
        hurry()
    }
}
