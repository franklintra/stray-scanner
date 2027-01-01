import Foundation

enum StorageMonitor {
    static let warningBytes: Int64 = 1_500_000_000
    static let stopBytes: Int64 = 500_000_000

    /// Asks a system service, so call it every few seconds and not for every frame.
    static func freeBytes() -> Int64? {
        // A new URL each time, because a URL caches its resource values.
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? home.resourceValues(forKeys: keys) else { return nil }
        // The first value includes the caches that iOS clears on demand. Some volumes report it as 0.
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        return values.volumeAvailableCapacity.map { Int64($0) }
    }

    /// The space that the files of a folder take on the disk.
    static func directorySize(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: url.absoluteURL, includingPropertiesForKeys: keys) else {
            return 0
        }
        var total: Int64 = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}
