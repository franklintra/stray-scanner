import AVFoundation
import UIKit

/// The first frame of a video, kept as a small JPEG in the Caches folder.
enum ThumbnailLoader {
    static var cacheFolder: URL {
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Thumbnails", isDirectory: true)
    }

    /// Returns nil when the video can't be read or when the task is cancelled.
    static func thumbnail(for folder: URL) async -> UIImage? {
        let cached = cacheFile(for: folder)
        if let image = UIImage(contentsOfFile: cached.path) {
            return image
        }
        let asset = AVURLAsset(url: folder.appendingPathComponent("rgb.mp4"))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 256, height: 256)
        let frame = await withTaskCancellationHandler {
            try? await generator.image(at: .zero).image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        guard let frame = frame, !Task.isCancelled else { return nil }
        // The camera writes landscape frames, and the app records with the phone upright.
        let image = UIImage(cgImage: frame, scale: 1, orientation: .right)
        try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        try? image.jpegData(compressionQuality: 0.8)?.write(to: cached, options: .atomic)
        return image
    }

    static func removeThumbnail(for folder: URL) {
        try? FileManager.default.removeItem(at: cacheFile(for: folder))
    }

    private static func cacheFile(for folder: URL) -> URL {
        return cacheFolder.appendingPathComponent(folder.lastPathComponent + ".jpg")
    }
}
