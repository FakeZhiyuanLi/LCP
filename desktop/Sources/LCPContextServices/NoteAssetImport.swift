import Foundation
import ImageIO
import UniformTypeIdentifiers
import LCPContextCore

/// Build 131: bringing a file into a note. The bytes become a content-addressed payload in the
/// library (the same 32 MiB cap as chat attachments); photos lose their location metadata first.
public enum NoteAssetImport {
    public static let maximumBytes = ChatAttachment.maximumBytes

    public enum Failure: Error, Equatable, LocalizedError {
        case tooLarge(name: String, bytes: Int)
        case empty(name: String)
        case unreadable(name: String)

        public var errorDescription: String? {
            switch self {
            case .tooLarge(let name, let bytes):
                let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                return "“\(name)” is \(size). Files in notes can be up to 32 MB."
            case .empty(let name): return "“\(name)” is empty."
            case .unreadable(let name): return "“\(name)” couldn't be read."
            }
        }
    }

    /// The bytes as they're stored, and what changed on the way in.
    public struct Prepared: Equatable, Sendable {
        public var data: Data
        public var name: String
        public var mediaType: String
        /// A photo's location (GPS) metadata was removed.
        public var removedLocation: Bool
        /// An image's pixel size, when it is one.
        public var pixelSize: CGSize?
    }

    /// The media type for a file name or, failing that, the bytes.
    public static func mediaType(name: String, data: Data) -> String {
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            if let mime = type.preferredMIMEType { return mime }
            // Types with no registered MIME type (Core Audio's .caf, for one) keep their family.
            let ext = ext.lowercased()
            if type.conforms(to: .audio) { return "audio/x-" + ext }
            if type.conforms(to: .movie) { return "video/x-" + ext }
            if type.conforms(to: .image) { return "image/x-" + ext }
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil), let identifier = CGImageSourceGetType(source) as String?,
           let mime = UTType(identifier)?.preferredMIMEType { return mime }
        return "application/octet-stream"
    }

    /// A safe file name: no path separators or control characters, at most 200 characters.
    public static func cleanName(_ name: String, fallback: String) -> String {
        let base = (name as NSString).lastPathComponent
            .components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return base.isEmpty || base == "." || base == ".." ? fallback : String(base.prefix(200))
    }

    /// Checks the size and removes a photo's location. Other files are stored exactly as given.
    public static func prepare(_ data: Data, name: String, mediaType: String? = nil) throws -> Prepared {
        let name = cleanName(name, fallback: "File")
        guard !data.isEmpty else { throw Failure.empty(name: name) }
        guard data.count <= maximumBytes else { throw Failure.tooLarge(name: name, bytes: data.count) }
        var type = mediaType ?? Self.mediaType(name: name, data: data)
        var out = Prepared(data: data, name: name, mediaType: type, removedLocation: false, pixelSize: nil)
        guard type.hasPrefix("image/"), let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return out }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        if let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int {
            out.pixelSize = CGSize(width: width, height: height)
        }
        guard hasLocation(source) else { return out }
        // Copy the image without re-encoding, leaving out GPS metadata.
        if let stripped = copyWithoutLocation(source) {
            out.data = stripped
            out.removedLocation = true
            return out
        }
        // A format ImageIO can't write (WebP, for example): re-encode as PNG with no metadata.
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure.unreadable(name: name) }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else { throw Failure.unreadable(name: name) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.unreadable(name: name) }
        type = "image/png"
        out.data = png as Data
        out.mediaType = type
        out.name = ((name as NSString).deletingPathExtension) + ".png"
        out.removedLocation = true
        return out
    }

    /// Whether any frame carries GPS metadata.
    public static func hasLocation(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return hasLocation(source)
    }

    private static func hasLocation(_ source: CGImageSource) -> Bool {
        (0..<CGImageSourceGetCount(source)).contains { index in
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
            if let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any], !gps.isEmpty { return true }
            if let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil),
               let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] {
                return tags.contains { (CGImageMetadataTagCopyPrefix($0) as String?) == "exif" && ((CGImageMetadataTagCopyName($0) as String?)?.hasPrefix("GPS") ?? false) }
            }
            return false
        }
    }

    private static func copyWithoutLocation(_ source: CGImageSource) -> Data? {
        guard let type = CGImageSourceGetType(source) else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type, CGImageSourceGetCount(source), nil) else { return nil }
        let options: [CFString: Any] = [kCGImageMetadataShouldExcludeGPS: true]
        var error: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(destination, source, options as CFDictionary, &error) else { return nil }
        let data = out as Data
        return hasLocation(data) ? nil : data
    }

    /// Stores prepared bytes as a payload and returns the asset a note links.
    @MainActor public static func store(_ prepared: Prepared, in repository: ContextRepository) throws -> NoteAsset {
        let reference = try repository.storePayload(prepared.data, mediaType: prepared.mediaType)
        return NoteAsset(sha256: reference.sha256, name: prepared.name, mediaType: prepared.mediaType, byteCount: reference.byteCount)
    }
}
