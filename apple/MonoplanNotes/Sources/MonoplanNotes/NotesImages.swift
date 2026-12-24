// Pictures in the notes (spec/notes-plan.md §5 "Images"), for both
// apps' editors: what is uploaded for one that is pasted, dropped or
// picked from the photo library, how large one is drawn, and the ones
// decoded this session. Which bytes are a picture is the core's rule
// (`imageMime`): PNG, JPEG, GIF and WebP by their bytes, never by a
// file's name or type. Drawing them is the app's.

import CoreGraphics
import Foundation
import ImageIO
import MonoplanCore
import UniformTypeIdentifiers

/// A picture's size in pixels, as its entry keeps it.
public struct NotesImageSize: Equatable {
    public let width: UInt32
    public let height: UInt32

    public init(width: UInt32, height: UInt32) {
        self.width = width
        self.height = height
    }
}

/// A picture the notes draw in place of a file's line: its size in
/// pixels, and the picture once its bytes are here. Until then its room
/// is held.
public struct NotesPicture {
    public let pixels: CGSize
    public let image: CGImage?
}

public enum NotesImages {
    /// The longest edge of a picture put in the notes, after it is shrunk.
    public static let maxEdge = 2048
    /// The tallest a picture is drawn, in points.
    public static let maxHeight: CGFloat = 480
    /// Above and below a picture in its line, as a file's card has.
    public static let rowGap: CGFloat = 2

    // MARK: Drawn

    /// The size a picture of `pixels` is drawn at in a line `width`
    /// wide: never larger than it is, wider than the line or taller
    /// than `maxHeight`.
    public static func drawnSize(_ pixels: CGSize, in width: CGFloat) -> CGSize {
        guard pixels.width > 0, pixels.height > 0, width > 0 else { return .zero }
        let scale = min(1, width / pixels.width, maxHeight / pixels.height)
        return CGSize(width: max(1, floor(pixels.width * scale)), height: max(1, ceil(pixels.height * scale)))
    }

    /// The line a picture takes in a text `width` wide.
    public static func rowHeight(_ picture: NotesPicture, in width: CGFloat) -> CGFloat {
        drawnSize(picture.pixels, in: width).height + rowGap * 2
    }

    /// Where the picture is drawn within its line's `row`.
    public static func rect(_ picture: NotesPicture, in row: CGRect) -> CGRect {
        let size = drawnSize(picture.pixels, in: row.width)
        return CGRect(x: row.minX, y: row.minY + rowGap, width: size.width, height: size.height)
    }

    /// The picture `data` is, decoded now and no larger than `maxEdge`;
    /// nil for bytes that are not one of the kinds drawn. A GIF is its
    /// first frame.
    public static func decode(_ data: Data) -> CGImage? {
        guard imageMime(bytes: data.prefix(32)) != nil,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    // MARK: Held

    private final class Held {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// The pictures decoded this session, by their file's id: an item
    /// opened again draws at once. In memory only; the bytes on disk
    /// are the engine's cache, still sealed.
    private static let held: NSCache<NSString, Held> = {
        let cache = NSCache<NSString, Held>()
        cache.totalCostLimit = 192 * 1024 * 1024
        return cache
    }()

    public static func held(_ id: String) -> CGImage? {
        held.object(forKey: id as NSString)?.image
    }

    public static func hold(_ image: CGImage, as id: String) {
        held.setObject(Held(image), forKey: id as NSString, cost: image.bytesPerRow * image.height)
    }

    // MARK: Uploaded

    /// What goes up for a file.
    public struct Prepared {
        public let url: URL
        /// Its size, when it is a picture that is drawn: its line is
        /// then an image's.
        public let size: NotesImageSize?
        /// `url` is a file made here, to be discarded once it is up.
        public let made: Bool
    }

    /// What goes up for the file at `url`. With `shrink` (a paste, a
    /// drop, a pick from the photo library; "File" keeps the original)
    /// a picture over `maxEdge` is made smaller, and one of a kind that
    /// is not drawn (HEIC, TIFF) is written as one that is: a JPEG, or
    /// a PNG where it has transparency. One that moves goes up as it
    /// is. Reads the file: not for the main thread.
    public static func prepare(_ url: URL, shrink: Bool) -> Prepared {
        let original = Prepared(url: url, size: nil, made: false)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              let pixels = pixelSize(of: source) else { return original }
        let head = (try? FileHandle(forReadingFrom: url)).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 32)
        } ?? Data()
        let kind = imageMime(bytes: head)
        let drawn = kind != nil
        let asIs = Prepared(url: url, size: drawn ? pixels : nil, made: false)
        guard shrink else { return asIs }
        let long = max(pixels.width, pixels.height)
        if drawn, long <= UInt32(maxEdge) { return asIs }
        if drawn, let all = try? Data(contentsOf: url, options: .mappedIfSafe), imageIsAnimated(bytes: all) {
            return asIs
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(Int(long), maxEdge),
        ] as CFDictionary) else { return asIs }
        let clear = kind != "image/jpeg" && hasClearPixel(image)
        let type: UTType = clear ? .png : .jpeg
        let name = url.deletingPathExtension().lastPathComponent + (clear ? ".png" : ".jpg")
        guard let to = try? AttachmentFiles.tempURL(name: name),
              let destination = CGImageDestinationCreateWithURL(to as CFURL, type.identifier as CFString, 1, nil)
        else { return asIs }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.85,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            AttachmentFiles.discard(to)
            return asIs
        }
        return Prepared(
            url: to, size: NotesImageSize(width: UInt32(image.width), height: UInt32(image.height)), made: true)
    }

    /// The picture's size as it is seen: a turned one has its sides
    /// the other way about.
    private static func pixelSize(of source: CGImageSource) -> NotesImageSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.uint32Value,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.uint32Value,
              width > 0, height > 0 else { return nil }
        let turned = ((properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return turned ? NotesImageSize(width: height, height: width) : NotesImageSize(width: width, height: height)
    }

    /// Whether any pixel lets something through.
    static func hasClearPixel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        let width = image.width, height = image.height
        guard width > 0, height > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let data = context.data else { return false }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        var at = 3
        let end = width * height * 4
        while at < end {
            if bytes[at] < 255 { return true }
            at += 4
        }
        return false
    }
}
