import Foundation
import ImageIO

/// Decodes the image a server sent, without trusting it.
enum ResponseImage {
    /// The longest side of a decoded image, more than a pane shows.
    private static let maximumSide = 4096

    /// ImageIO reads more, but a small file can take it hours: one made of drawing commands, such as PDF or PICT, or a
    /// JPEG XL, whose hidden layers it decodes in full.
    private static let types: Set<String> = [
        "public.png", "public.jpeg", "public.mpo-image", "com.compuserve.gif", "org.webmproject.webp", "public.heic", "public.heics",
        "public.heif", "public.avif", "public.avis", "public.jpeg-2000", "public.tiff", "com.microsoft.bmp", "com.microsoft.ico",
        "com.microsoft.cur", "com.apple.icns"
    ]

    /// `nil` for anything but one of `types` of at most `maximumPixels`, whose few bytes can decode to gigabytes.
    static func decode(_ data: Data, maximumPixels: Int = 100_000_000) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, types.contains(type) else {
            return nil
        }
        // An HEIF's main image can come after others.
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, height <= maximumPixels / width, !hasOverlay(data) else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // Turned as its metadata says.
            kCGImageSourceCreateThumbnailWithTransform: true,
            // Never left to its first drawing, on the main thread.
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSide
        ] as CFDictionary)
    }

    /// Whether an AVIF or HEIF holds an image drawn from others (`iovl`). Those can be overlays too, so a few that each
    /// use the next one twice double the work at every level. Found by the entry that states an item's type, wherever it
    /// is, so a malformed box around it can't hide one.
    static func hasOverlay(_ data: Data) -> Bool {
        let entry = Data("infe".utf8)
        var start = data.startIndex
        while let type = data.range(of: Data("iovl".utf8), in: start..<data.endIndex) {
            // After the entry's own type come its size when that takes 8 bytes, its version and flags, the item's ID (2 bytes,
            // or 4), and 2 bytes more.
            if [12, 14, 20, 22].contains(where: { data[..<type.lowerBound].suffix($0).starts(with: entry) }) {
                return true
            }
            start = type.upperBound
        }
        return false
    }
}
