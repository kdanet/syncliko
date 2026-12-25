import Foundation
import Network

/// Bonjour (§1). A device announces itself under a random name, with a tag per network that only members can recognise.
enum Discovery {
    struct Found: Sendable, Equatable {
        let instance: String
        let place: NWEndpoint
        let tags: [String]
        /// The device's name while it is open for pairing.
        let pairing: String?
        let key: DeviceKey?
    }

    static func instance() -> String { String(b64(randomData(9)).map { $0 == "-" || $0 == "_" ? "x" : $0 }) }

    static func tag(_ net: Hash, _ instance: String) -> String { String(Hash.of(Data("tag".utf8), net.data, Data(instance.utf8)).description.prefix(12)) }

    static func record(_ nets: [Hash], instance: String, pairing: (name: String, key: DeviceKey)?) -> NWTXTRecord {
        var record = NWTXTRecord(["v": "2", "t": nets.map { tag($0, instance) }.joined(separator: ",")])
        if let pairing {
            record["p"] = "1"
            record["n"] = pairing.name
            record["k"] = pairing.key.description
        }
        return record
    }

    static func read(_ instance: String, _ place: NWEndpoint, _ record: NWTXTRecord) -> Found {
        Found(
            instance: instance, place: place, tags: (record["t"] ?? "").split(separator: ",").map(String.init),
            pairing: record["p"] == "1" ? record["n"] : nil, key: record["k"].flatMap { DeviceKey($0) }
        )
    }

    /// `changed` gets everybody there is, `failed` is called when Bonjour gives up, both on `queue`.
    static func browse(except own: String, queue: DispatchQueue, changed: @escaping @Sendable ([Found]) -> Void, failed: @escaping @Sendable () -> Void) -> NWBrowser {
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: NetworkProtocol.bonjourType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { results, _ in
            changed(results.compactMap { result in
                guard case .service(let name, _, _, _) = result.endpoint, name != own, case .bonjour(let record) = result.metadata else { return nil }
                return read(name, result.endpoint, record)
            })
        }
        browser.stateUpdateHandler = { if case .failed = $0 { failed() } }
        browser.start(queue: queue)
        return browser
    }
}
