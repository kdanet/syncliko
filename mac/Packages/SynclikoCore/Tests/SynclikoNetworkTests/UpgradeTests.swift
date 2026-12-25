import Foundation
import Testing
@testable import SynclikoNetwork

/// From version 1 to version 2 without a new pairing, and what an app with both needs from the core.
@Suite(.serialized) struct UpgradeTests {
    /// What the two apps do with the keys they told each other.
    @discardableResult private func upgrade(_ phone: TestDevice, on mac: TestDevice, again: Bool = false) async throws -> Hash {
        let net = try await mac.node.admit(phone.node.publicKey, name: "Pixel", os: "android", again: again)
        await phone.node.expect(net, from: mac.node.publicKey, name: "Mac", hosts: ["", "127.0.0.1"], port: await mac.node.port)
        return net
    }

    @Test func goesOnWithoutANewPairing() async throws {
        let (mac, phone, second) = try await (TestDevice("Mac"), TestDevice("Pixel"), TestDevice("Tablet"))
        let net = try await upgrade(phone, on: mac)
        try await mac.sees(1)
        try await phone.sees(1)
        #expect(await phone.node.status().networks == [net])
        #expect(await mac.node.status().devices.first?.isLimited == false)
        let count = await mac.node.network(net)?.count
        #expect(try await upgrade(phone, on: mac) == net, "said twice")
        #expect(await mac.node.network(net)?.count == count, "nothing is signed twice")
        // The next one comes into the same network, and both know each other.
        #expect(try await upgrade(second, on: mac) == net)
        try await mac.sees(2)
        try await phone.until("told of the tablet") { $0.devices.count == 2 }
        await phone.copy("после перехода")
        try await mac.gets("после перехода")
        try await second.gets("после перехода")
        for device in [mac, phone, second] { await device.stop() }
    }

    @Test func thePromiseSurvivesARestart() async throws {
        let (mac, phone) = try await (TestDevice("Mac"), TestDevice("Pixel"))
        let port = await mac.node.port
        let net = try await mac.node.admit(phone.node.publicKey, name: "Pixel", os: "android")
        await phone.node.expect(net, from: mac.node.publicKey, name: "Mac", hosts: ["127.0.0.1"], port: port)
        await phone.node.stop()
        let again = try await TestDevice(restarted: phone)
        try await again.sees(1)
        await mac.stop()
        await again.stop()
    }

    /// The user removed the phone while it was on its way.
    @Test func removedHalfwayIsOut() async throws {
        let (mac, phone) = try await (TestDevice("Mac"), TestDevice("Pixel"))
        let net = try await mac.node.admit(phone.node.publicKey, name: "Pixel", os: "android")
        try await mac.node.remove([phone.key])
        await phone.node.expect(net, from: mac.node.publicKey, name: "Mac", hosts: ["127.0.0.1"], port: await mac.node.port)
        try await phone.log.wait("a no") { if case .pairingFailed(.lost) = $0 { () } else { nil } }
        #expect(await phone.node.status().networks.isEmpty)
        // It isn't let in again by itself, only when a person says so.
        await #expect(throws: NetworkNode.Failure.wasRemoved) { try await mac.node.admit(phone.node.publicKey, name: "Pixel", os: "android") }
        #expect(await mac.node.status().devices.isEmpty)
        #expect(try await upgrade(phone, on: mac, again: true) == net)
        try await mac.sees(1)
        await mac.stop()
        await phone.stop()
    }

    @Test func refusesWhatIsNoKey() async throws {
        let mac = try await TestDevice("Mac")
        for key in [Data(), Data("nonsense".utf8), mac.node.publicKey, mac.node.publicKey.dropLast(), PublicKey.p384Prefix + Data(repeating: 4, count: 97)] {
            await #expect(throws: NetworkNode.Failure.notAllowed) { try await mac.node.admit(Data(key), name: "?", os: "") }
        }
        #expect(await mac.node.status().networks.isEmpty, "no network is started for nothing")
        await mac.stop()
    }

    /// A Mac that somebody removed from their network starts one of its own.
    @Test func aRemovedMacStartsItsOwn() async throws {
        let (pc, mac, phone) = try await (TestDevice("PC"), TestDevice("Mac"), TestDevice("Pixel"))
        try await pair(pc, mac)
        try await mac.sees(1)
        let old = await mac.node.status().networks
        try await pc.node.remove([mac.key])
        try await mac.until("out") { $0.networks.isEmpty }
        let net = try await upgrade(phone, on: mac)
        #expect(!old.contains(net))
        try await mac.sees(1)
        for device in [pc, mac, phone] { await device.stop() }
    }

    /// Switched off here once, and now paired again with the old code: that was a person.
    @Test func addedAgainItIsSwitchedOn() async throws {
        let (mac, phone) = try await (TestDevice("Mac"), TestDevice("Pixel"))
        try await upgrade(phone, on: mac)
        try await mac.sees(1)
        await mac.node.setDevice(phone.key, on: false)
        try await upgrade(phone, on: mac)
        #expect(await mac.node.status().devices.first?.isOff == true, "not by itself")
        try await upgrade(phone, on: mac, again: true)
        #expect(await mac.node.status().devices.first?.isOff == false)
        try await mac.sees(1)
        await mac.stop()
        await phone.stop()
    }

    /// Phones with version 1 share the clipboard through the Mac, so both sides are told of them, whoever adds the other.
    @Test(arguments: [true, false]) func oldPhonesCount(macInvites: Bool) async throws {
        let (mac, pc) = try await (TestDevice("Mac"), TestDevice("PC"))
        await mac.node.setAlongside(2)
        let (inviter, joiner) = macInvites ? (mac, pc) : (pc, mac)
        await joiner.node.join(.invite(try await inviter.node.openPairing().url))
        for device in [mac, pc] {
            let count = try await device.log.wait("digits") { if case .compare(_, _, _, let devices, _, _) = $0 { devices } else { nil } }
            #expect(count == 4)
        }
        await mac.stop()
        await pc.stop()
    }

    /// Let in halfway and forgotten by the phone, which is then paired by a code: it's in the network already.
    @Test func pairedOnceMoreItCountsOnce() async throws {
        let (mac, phone) = try await (TestDevice("Mac"), TestDevice("Pixel"))
        _ = try await mac.node.admit(phone.node.publicKey, name: "Pixel", os: "android")
        await phone.node.join(.invite(try await mac.node.openPairing().url))
        for device in [phone, mac] {
            let count = try await device.log.wait("digits") { if case .compare(_, _, _, let devices, _, _) = $0 { devices } else { nil } }
            #expect(count == 2)
        }
        await mac.stop()
        await phone.stop()
    }

    // MARK: - A copy whose content comes later

    @Test func anUnreadCopyKeepsItsPlace() async throws {
        let (mac, phone) = try await (TestDevice("Mac"), TestDevice("Pixel"))
        try await pair(mac, phone)
        try await mac.sees(1)
        try await phone.sees(1)
        // Copied before the phone's, read after it: too late.
        let early = await mac.node.copied()
        try await Task.sleep(for: .milliseconds(5)) // or both may have the same stamp
        await phone.copy("позже")
        try await mac.gets("позже")
        #expect(await mac.node.isCurrent(early.id) == false)
        #expect(await mac.node.copy(.text("раньше"), as: early) == 0)
        #expect(await mac.node.current()?.text == "позже")
        // Copied after it, and nothing is sent in between.
        let late = await mac.node.copied()
        #expect(await mac.node.current() == nil, "the old one is out of date")
        #expect(await mac.node.copy(.text("последнее"), as: late) == 1)
        try await phone.gets("последнее")
        // The same again: as if nothing had happened.
        let same = await mac.node.copied()
        await mac.node.takeBack(same)
        #expect(await mac.node.current()?.text == "последнее")
        #expect(await mac.node.isCurrent(late.id))
        await mac.stop()
        await phone.stop()
    }

    @Test func doesNotGoBackWhereItCameFrom() async throws {
        let (mac, phone, pc) = try await (TestDevice("Mac"), TestDevice("Pixel"), TestDevice("PC"))
        try await pair(mac, phone)
        try await pair(mac, pc)
        for device in [mac, phone, pc] { try await device.sees(2) }
        // From the phone over version 1, just before it came over to version 2.
        #expect(await mac.node.copy(.text("с телефона"), except: [phone.key]) == 1)
        try await pc.gets("с телефона")
        await mac.copy("следующее")
        let next = try await phone.log.wait("a clip") { if case .clip(let clip, _, _) = $0 { clip.text } else { nil } }
        #expect(next == "следующее", "nobody passed the other one on to it")
        for device in [mac, phone, pc] { await device.stop() }
    }

    // MARK: - Files

    @Test func theAppPutsFilesInTheirPlace() async throws {
        let (mac, phone) = try await (TestDevice("Mac") { folder, name in
            if name == "bad.txt" { throw CocoaError(.fileWriteNoPermission) }
            let place = folder.deletingLastPathComponent().appending(path: "kept " + name)
            try FileManager.default.moveItem(at: folder, to: place)
            return place
        }, TestDevice("Pixel"))
        try await pair(mac, phone)
        try await phone.sees(1)
        try await mac.sees(1)
        let file = phone.folder.appending(path: "3F2A.zip")
        try Data("zip".utf8).write(to: file)
        #expect(try await phone.node.sendFile(file, to: mac.key, id: "my-id", name: "Photos.zip") == "my-id")
        let place = try #require(try await mac.file())
        #expect(place.lastPathComponent == "kept Photos.zip")
        #expect(try Data(contentsOf: place) == Data("zip".utf8))
        try await phone.node.sendFile(file, to: mac.key, name: "bad.txt")
        await #expect(throws: NetworkTransfer.Failure.failed) { try await mac.file() }
        let left = try FileManager.default.contentsOfDirectory(atPath: mac.folder.appending(path: "received").path)
        #expect(left == ["kept Photos.zip"], "nothing is left of the one that couldn't be kept")
        await mac.stop()
        await phone.stop()
    }
}
