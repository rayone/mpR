import AVFoundation
import AppKit
import SwiftUI
import ImageIO

/// The front cover embedded in an audio file, read in-process so no Python worker is involved in drawing the queue.
///
/// AVFoundation maps each container's own picture field (an ID3 `APIC` frame, an MP4 `covr` atom) to one common artwork
/// item. Loading is asynchronous and off the main actor; the caller cancels it when the track changes. Results are cached,
/// so every revisit of a track decodes the picture once.
enum CoverArt {
    /// Longest side kept after decoding. A cover is drawn behind a panel, so full resolution would only cost memory.
    static let maxPixels = 1024

    /// A cached outcome. `image` is nil for a file that has no picture, so that is not looked up again either.
    struct Loaded: Sendable {
        let image: CGImage
        let darkRamp: [UInt32]
        let lightRamp: [UInt32]
    }

    struct ArtworkInfo: Sendable {
        let image: CGImage
        let width: Int
        let height: Int
        let bytes: Int
        let format: String
    }

    /// Reads the embedded artwork alongside original pixel dimensions, byte size, and image format.
    static func inspect(url: URL) async -> ArtworkInfo? {
        guard let data = await embeddedData(in: url), !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = downscaled(data) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawW = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let rawH = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
        let uti = CGImageSourceGetType(source) as String? ?? ""
        return ArtworkInfo(image: image, width: rawW ?? image.width, height: rawH ?? image.height,
                           bytes: data.count, format: formatName(for: uti))
    }

    private static func formatName(for uti: String) -> String {
        switch uti {
        case "public.jpeg": "JPEG"
        case "public.png": "PNG"
        case "org.webmproject.webp", "public.webp": "WebP"
        case "public.tiff": "TIFF"
        case "com.compuserve.gif": "GIF"
        default: uti.split(separator: ".").last.map { String($0).uppercased() } ?? "Image"
        }
    }

    private final class Entry {
        let value: Loaded?
        init(_ value: Loaded?) { self.value = value }
    }
    /// A 1024 px cover is about 4 MB. The limit keeps a long set from holding hundreds of MB on an 8 GB Mac.
    private nonisolated(unsafe) static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = 64 << 20
        return cache
    }()

    /// The audio revision names the sound, not the picture: re-tagging a cover leaves it unchanged. The file's modification
    /// date moves with the tag write, so both go into the key.
    private static func cacheKey(_ revision: String, _ modified: Date) -> NSString {
        "\(revision)|\(modified.timeIntervalSinceReferenceDate)" as NSString
    }

    /// The cover of the file at `url`, or nil when it has none or cannot be read. `revision` and `modified` are the cache key.
    static func load(url: URL, revision: String, modified: Date) async -> CGImage? {
        await loadWithPalette(url: url, revision: revision, modified: modified)?.image
    }

    /// Loads the cover along with its cached dark and light visualizer ramps (computed once off the main actor).
    static func loadWithPalette(url: URL, revision: String, modified: Date) async -> Loaded? {
        let key = cacheKey(revision, modified)
        if let hit = cache.object(forKey: key) { return hit.value }
        let image = await embeddedData(in: url).flatMap(downscaled)
        // A cancelled load may have stopped early; remembering "no cover" for it would hide a real cover later.
        guard !Task.isCancelled else { return nil }
        let loaded = image.map { img in
            Loaded(image: img,
                   darkRamp: CoverPalette.ramp(from: img, isDark: true),
                   lightRamp: CoverPalette.ramp(from: img, isDark: false))
        }
        cache.setObject(Entry(loaded), forKey: key, cost: loaded.map { $0.image.bytesPerRow * $0.image.height } ?? 1)
        return loaded
    }

    /// AVFoundation maps an ID3 `APIC` frame and an MP4 `covr` atom to the common artwork key. A FLAC `PICTURE` block is
    /// not mapped: it arrives as the Vorbis item `METADATA_BLOCK_PICTURE`, whose data is already the plain image bytes.
    private static let vorbisPicture = "vorb/METADATA_BLOCK_PICTURE"

    private static func embeddedData(in url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        if let common = try? await asset.load(.commonMetadata) {
            for item in AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierArtwork) {
                if let data = try? await item.load(.dataValue), !data.isEmpty { return data }
            }
        }
        guard let all = try? await asset.load(.metadata) else { return nil }
        for item in all where item.identifier?.rawValue == vorbisPicture {
            if let data = try? await item.load(.dataValue), !data.isEmpty { return data }
        }
        return nil
    }

    /// Decodes at no more than `maxPixels` on the long side, without ever holding the full-size bitmap.
    static func downscaled(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// The cover drawn to fill exactly `size`, cropped at the edges. The size is explicit on purpose: a fill-mode image in a
/// flexible frame lays out at its own proportions, so a square cover made a wide, short panel as tall as it was wide and
/// pushed the queue out of view.
struct CoverLayer: View {
    let image: CGImage
    let size: CGSize
    let opacity: Double

    var body: some View {
        Image(decorative: image, scale: 1)
            .resizable().scaledToFill()
            .frame(width: size.width, height: size.height)
            .clipped()
            .opacity(opacity)
            .allowsHitTesting(false)
    }
}
