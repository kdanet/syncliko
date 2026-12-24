import Foundation

public enum FileName {
    /// A name from another device as one that is safe to save under. The same rule as on Android (PROTOCOL.md §7): no separators,
    /// control characters or leading dots, and at most 200 bytes, because file systems stop at 255 and " 2" may have to fit in.
    public static func safe(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: name.unicodeScalars.filter {
            $0.properties.generalCategory != .control && !"/\\:".unicodeScalars.contains($0)
        })
        // Dots and spaces go together, or " .profile" would come out hidden.
        let bare = String(scalars.drop { $0 == "." || $0.properties.isWhitespace }).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !bare.isEmpty else { return "file" }
        guard bare.utf8.count > maxLength else { return bare }

        // The extension says what the file is, so the rest of the name is what gets shorter.
        var suffix = bare.lastIndex(of: ".").map { bare[$0...] } ?? ""
        if suffix.utf8.count > maxExtensionLength { suffix = "" }
        var room = maxLength - suffix.utf8.count
        let stem = bare.dropLast(suffix.count).unicodeScalars.prefix {
            room -= UTF8.width($0)
            return room >= 0
        }
        return String(stem).trimmingCharacters(in: .whitespacesAndNewlines) + suffix
    }

    private static let maxLength = 200
    /// What follows the last dot is an extension only if it's short: "Dr. Strangelove, or how I learned…" has none.
    private static let maxExtensionLength = 20
}
