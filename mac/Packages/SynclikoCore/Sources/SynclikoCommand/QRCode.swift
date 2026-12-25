import CoreImage
import CoreImage.CIFilterBuiltins

/// A QR code out of half blocks. Both colours are set, or the code couldn't be scanned on a light or a dark theme.
enum QRCode {
    static func text(_ link: String) -> String {
        let rows = modules(link), size = rows.count, margin = 3
        if size == 0 { return "" }
        func isDark(_ x: Int, _ y: Int) -> Bool { rows.indices.contains(y) && rows[y].indices.contains(x) && rows[y][x] }
        return stride(from: -margin, to: size + margin, by: 2).map { y in
            "\u{1B}[38;2;0;0;0;48;2;255;255;255m" + (-margin..<size + margin).map { x in
                switch (isDark(x, y), isDark(x, y + 1)) {
                case (true, true): "█"
                case (true, false): "▀"
                case (false, true): "▄"
                case (false, false): " "
                }
            }.joined() + "\u{1B}[0m\n"
        }.joined()
    }

    /// Rows from the top, without a margin; true is dark.
    static func modules(_ link: String) -> [[Bool]] {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.utf8)
        filter.correctionLevel = "L"
        // One pixel per module.
        guard let image = filter.outputImage else { return [] }
        let width = Int(image.extent.width), height = Int(image.extent.height)
        var pixels = [UInt8](repeating: 255, count: width * height)
        CIContext(options: [.useSoftwareRenderer: true, .workingColorSpace: NSNull()])
            .render(image, toBitmap: &pixels, rowBytes: width, bounds: image.extent, format: .R8, colorSpace: nil)
        let rows = (0..<height).map { y in (0..<width).map { pixels[y * width + $0] < 128 } }
        // The filter leaves a margin of its own.
        let columns = (0..<width).filter { x in rows.contains { $0[x] } }
        guard let left = columns.first, let right = columns.last else { return [] }
        return rows.filter { $0.contains(true) }.map { Array($0[left...right]) }
    }
}
