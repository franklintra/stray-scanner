//
//  ShareUtility.swift
//  StrayScanner
//
//  Created by Claude on 6/24/25.
//

import Foundation

enum ShareError: LocalizedError, Equatable {
    case missingFiles
    case notEnoughSpace(needed: Int64, free: Int64)

    var errorDescription: String? {
        switch self {
            case .missingFiles:
                return "The files of this recording are not on the phone any more."
            case .notEnoughSpace(let needed, let free):
                return "The export needs \(RecordingFormat.size(needed)) of free space, and the phone has \(RecordingFormat.size(free)). "
                    + "Free \(RecordingFormat.size(needed - free)) more, or copy the folder of the recording to a computer with a cable."
        }
    }
}

/// Makes the ZIP archive of a recording for the share sheet.
enum ShareUtility {
    // One archive at a time: a cancelled one can still be writing when the next one starts.
    private static let queue = DispatchQueue(label: "exportQueue", qos: .userInitiated)

    static var exportFolder: URL {
        return FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    /// Returns the URL of a temporary archive. The caller deletes it.
    /// Throws CancellationError when the task is cancelled before the archive is complete.
    static func createArchive(
        of folder: URL,
        named name: String,
        freeBytes: @escaping () -> Int64? = { StorageMonitor.freeBytes() }
    ) async throws -> URL {
        try Task.checkCancellation()
        let coordinator = NSFileCoordinator()
        do {
            let archive = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                    queue.async {
                        continuation.resume(with: Result {
                            try makeArchive(of: folder, named: name, coordinator: coordinator, freeBytes: freeBytes)
                        })
                    }
                }
            } onCancel: {
                coordinator.cancel()
            }
            // The ZIP can be complete before iOS sees the cancellation.
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: archive)
                throw CancellationError()
            }
            return archive
        } catch let error as CocoaError where error.code == .userCancelled {
            throw CancellationError()
        }
    }

    /// The size of the folder plus a margin: PNG and video files don't get smaller in a ZIP.
    static func spaceNeeded(forFolderOf size: Int64) -> Int64 {
        return size + size / 20 + 100_000_000
    }

    /// The archives that a closed or crashed app left behind, with those that iOS was still writing.
    static func leftovers() -> [URL] {
        let fileManager = FileManager.default
        let temporary = fileManager.temporaryDirectory
        let exports = (try? fileManager.contentsOfDirectory(atPath: exportFolder.path)) ?? []
        let unfinished = ((try? fileManager.contentsOfDirectory(atPath: temporary.path)) ?? [])
            .filter { $0.hasPrefix("CoordinatedZipFile") }
        return exports.map { exportFolder.appendingPathComponent($0) }
            + unfinished.map { temporary.appendingPathComponent($0) }
    }

    private static func makeArchive(
        of folder: URL,
        named name: String,
        coordinator: NSFileCoordinator,
        freeBytes: () -> Int64?
    ) throws -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: folder.path) else { throw ShareError.missingFiles }
        let needed = spaceNeeded(forFolderOf: StorageMonitor.directorySize(folder))
        if let free = freeBytes(), free < needed {
            throw ShareError.notEnoughSpace(needed: needed, free: free)
        }

        try fileManager.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let archive = exportFolder.appendingPathComponent(name + ".zip")
        try? fileManager.removeItem(at: archive)

        var coordinatorError: NSError?
        var result: Result<URL, Error> = .failure(ShareError.missingFiles)
        coordinator.coordinate(readingItemAt: folder, options: [.forUploading], error: &coordinatorError) { zip in
            // iOS deletes its ZIP after this block. A move keeps it without a second copy.
            result = Result {
                try fileManager.moveItem(at: zip, to: archive)
                return archive
            }
        }
        if let error = coordinatorError {
            throw error
        }
        return try result.get()
    }
}
