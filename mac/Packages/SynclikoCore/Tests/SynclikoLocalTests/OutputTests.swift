import CoreImage
import Foundation
import SynclikoLocal
import Testing
@testable import SynclikoCommand

struct OutputTests {
    @Test func rows() {
        #expect(DeviceInfo(key: "k", name: "Pixel 11", os: "android", state: "connected").row == "Pixel 11                 android   connected")
        #expect(DeviceInfo(key: "k", name: "vps-1", os: "linux", state: "overlay", limited: true, addedBy: "Mac").row
                == "vps-1                    linux     connected, not on this network, server, added by Mac")
        #expect(DeviceInfo(key: "k", name: "a", os: "macos", state: "away").row.hasSuffix("away, never seen"))
        #expect(DeviceInfo(key: "k", name: "\u{1B}[2Ja", os: "macos", state: "off").row.hasPrefix("\u{FFFD}[2Ja"))
    }

    @Test func times() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func ago(_ seconds: Double) -> String { SynclikoCommand.ago(UInt64((now.timeIntervalSince1970 - seconds) * 1000), now: now) }
        #expect([0, 59, 60, 3_599, 3_600, 86_399, 86_400, -500].map(ago) == ["just now", "just now", "1 min ago", "59 min ago", "1 h ago", "23 h ago", "1 days ago", "just now"])
    }

    @Test func nothingControlsTheTerminal() {
        #expect(harmless("a\tb\nc\u{1B}]0;x\u{07}\r\u{9B}") == "a\tb\nc\u{FFFD}]0;x\u{FFFD}\u{FFFD}\u{FFFD}")
        #expect(harmless("Привет 👋🏽") == "Привет 👋🏽")
    }

    @Test func theAppAroundTheProgram() {
        #expect(Place.app(around: URL(filePath: "/Applications/Syncliko.app/Contents/Helpers/syncliko"))?.path(percentEncoded: false).hasPrefix("/Applications/Syncliko.app") == true)
        #expect(Place.app(around: URL(filePath: "/usr/local/bin/syncliko")) == nil)
        #expect(Place.app(around: URL(filePath: "/x/Contents/Helpers/syncliko")) == nil)
    }

    /// Read back by macOS from the very characters that go to the terminal.
    @Test func theCodeCanBeScanned() throws {
        let link = "syncliko://pair/" + String(repeating: "AJ7QK2MZ5XWPRT3VBN4H", count: 11)
        let lines = QRCode.text(link).split(separator: "\n").map { $0.replacing(/\u{1B}\[[0-9;]*m/, with: "") }
        #expect(Set(lines.map(\.count)).count == 1)
        let scale = 4, width = lines[0].count * scale, height = lines.count * 2 * scale
        var pixels = [UInt8](repeating: 255, count: width * height)
        for (row, line) in lines.enumerated() {
            for (column, character) in line.enumerated() {
                for (half, isDark) in ["█▀".contains(character), "█▄".contains(character)].enumerated() where isDark {
                    for y in 0..<scale { for x in 0..<scale { pixels[((row * 2 + half) * scale + y) * width + column * scale + x] = 0 } }
                }
            }
        }
        let image = CIImage(bitmapData: Data(pixels), bytesPerRow: width, size: CGSize(width: width, height: height), format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil))
        #expect(detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString } == [link])
    }
}
