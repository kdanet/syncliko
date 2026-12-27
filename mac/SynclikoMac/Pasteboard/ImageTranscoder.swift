import Foundation
import ImageIO
import SynclikoProtocol
import UniformTypeIdentifiers

/// Turns whatever image a Mac app copied into something the phone can show, touching the pixels as little
/// as possible: PNG and JPEG travel untouched (re-encoding a 3 MB photo as PNG takes seconds, triples its
/// size and drops the EXIF rotation), everything else is converted once, upright.
enum ImageTranscoder {
    /// Image bytes and their MIME type, or nil if this isn't an image or it can't be made to fit.
    static func portable(_ data: Data, limit: Int = SynclikoProtocol.maxClipSize) -> (data: Data, mime: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }) else { return nil }
        if data.count <= limit {
            if type == .png { return (data, "image/png") }
            if type == .jpeg { return (data, "image/jpeg") }
        }
        guard let image = uprightImage(source) else { return nil }
        // Photos (HEIC, oversized JPEG) stay lossy: as PNG they would be several times larger.
        let isPhoto = type == .jpeg || type.conforms(to: .heic) || type.conforms(to: .heif)
        if !isPhoto, let png = encode(image, as: .png), png.count <= limit { return (png, "image/png") }
        for quality in [0.9, 0.75, 0.6] {
            if let jpeg = encode(image, as: .jpeg, quality: quality), jpeg.count <= limit { return (jpeg, "image/jpeg") }
        }
        return nil
    }

    /// A small upright preview; decodes only as much of the image as it needs.
    static func thumbnail(_ data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary)
    }

    /// As it's seen, with its EXIF orientation. Doesn't decode the image.
    static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else { return nil }
        let isTurned = ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return isTurned ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// The full-size image with its EXIF orientation applied.
    private static func uprightImage(_ source: CGImageSource) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if orientation == 1 { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard max(width, height) > 0 else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ] as CFDictionary)
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let options = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
