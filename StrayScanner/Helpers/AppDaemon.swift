//
//  AppDaemon.swift
//  StrayScanner
//
//  Created by Kenneth Blomqvist on 1/17/21.
//  Copyright © 2021 Stray Robots. All rights reserved.
//

import AVFoundation
import Combine
import CoreData
import Foundation

extension Notification.Name {
    static let sessionsChanged = Notification.Name("sessionsChanged")
}

/// Keeps the list of recordings and the folders on the disk in step.
///
/// A deletion first renames the folder to a trash name, which is instant, then removes the
/// files, then removes the entry. If the app stops in between, the next launch finishes it.
@MainActor
final class AppDaemon: ObservableObject {
    /// A message for the user about a deletion or a rename that failed.
    @Published var failure: String?
    /// The removal of the files of the last deletion.
    private(set) var removal: Task<Void, Never>?

    let documents: URL
    private let dataContext: NSManagedObjectContext
    private var deleting: Set<NSManagedObjectID> = []

    private struct Deletion {
        let item: RecordingItem
        let trash: URL?
    }

    init(dataContext: NSManagedObjectContext, documents: URL = Recording.documents) {
        self.dataContext = dataContext
        self.documents = documents
    }

    // MARK: Launch

    /// Finishes interrupted work. Lists the folders before it returns, so that
    /// a recording or an export that starts later is never touched.
    @discardableResult
    func start() -> Task<Void, Never> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: documents.path)) ?? []
        let folders = names.map { documents.appendingPathComponent($0, isDirectory: true) }
        let garbage = folders.filter { RecordingFiles.isTrash($0) } + ShareUtility.leftovers()
        let candidates = folders.filter { !RecordingFiles.isTrash($0) }
        return Task {
            removeDeletedEntries()
            await restoreOrphans(among: candidates)
            await Task.detached(priority: .utility) {
                garbage.forEach { try? FileManager.default.removeItem(at: $0) }
            }.value
            NotificationCenter.default.post(name: .sessionsChanged, object: nil)
        }
    }

    private func restoreOrphans(among folders: [URL]) async {
        // When the entries can't be read, every folder would look like an orphan.
        guard let known = try? knownFolderNames() else { return }
        for folder in folders where !known.contains(folder.lastPathComponent) && RecordingFiles.isDataset(folder) {
            let createdAt = RecordingFiles.creationDate(of: folder)
            let duration = await RecordingFiles.duration(of: folder)
            do {
                let current = try knownFolderNames()
                if current.contains(folder.lastPathComponent) { continue }
                let recording = NSEntityDescription.insertNewObject(forEntityName: "Recording", into: dataContext) as! Recording
                recording.id = UUID()
                recording.name = "Recording \(current.count)"
                recording.createdAt = createdAt
                recording.duration = duration
                recording.rgbFilePath = folder.lastPathComponent + "/rgb.mp4"
                recording.depthFilePath = folder.lastPathComponent + "/depth"
                try dataContext.save()
            } catch let error {
                dataContext.rollback()
                print("Could not restore \(folder.lastPathComponent). \(error.localizedDescription)")
            }
        }
    }

    private func knownFolderNames() throws -> Set<String> {
        return Set(try recordings().compactMap { $0.directoryPath(in: documents)?.lastPathComponent })
    }

    // MARK: List

    /// The recordings, the newest first, without those that are being deleted.
    func items() throws -> [RecordingItem] {
        return try recordings()
            .filter { !deleting.contains($0.objectID) }
            .map { RecordingItem($0, documents: documents) }
    }

    func item(_ id: NSManagedObjectID) -> RecordingItem? {
        return recording(id).map { RecordingItem($0, documents: documents) }
    }

    /// Removes the entries whose folder the user deleted or moved in Finder or in the Files app.
    func removeDeletedEntries() {
        do {
            // A folder that can't be read at this moment is not a deleted folder.
            _ = try FileManager.default.contentsOfDirectory(atPath: documents.path)
            let gone = try recordings().filter { recording in
                guard !deleting.contains(recording.objectID) else { return false }
                return recording.directoryPath(in: documents).map { RecordingFiles.isMissing($0) } ?? false
            }
            if gone.isEmpty { return }
            gone.forEach { dataContext.delete($0) }
            try dataContext.save()
            NotificationCenter.default.post(name: .sessionsChanged, object: nil)
        } catch let error {
            dataContext.rollback()
            print("Could not check the recordings. \(error.localizedDescription)")
        }
    }

    /// An empty name brings back the date as the title.
    func rename(_ id: NSManagedObjectID, to name: String) {
        guard let recording = recording(id) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        recording.name = trimmed.isEmpty ? "Recording" : trimmed
        do {
            try dataContext.save()
        } catch let error {
            dataContext.rollback()
            failure = "The name could not be saved. \(error.localizedDescription)"
        }
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
    }

    // MARK: Deletion

    /// Takes the recordings off the list at once. Returns when their folders have the trash name,
    /// and `removal` ends when the files are gone. Returns false if a folder could not be renamed.
    @discardableResult
    func delete(_ ids: [NSManagedObjectID]) async -> Bool {
        let targets = ids.filter { !deleting.contains($0) }.compactMap { item($0) }
        deleting.formUnion(targets.map { $0.id })
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)

        let documents = self.documents
        var deletions: [Deletion] = []
        var failed: [(RecordingItem, Error)] = []
        for target in targets {
            do {
                let trash = try await Task.detached(priority: .userInitiated) {
                    try target.folder.flatMap { try RecordingFiles.moveToTrash($0, in: documents) }
                }.value
                deletions.append(Deletion(item: target, trash: trash))
            } catch let error {
                failed.append((target, error))
            }
        }
        keep(failed)
        removal = Task { await finish(deletions) }
        return failed.isEmpty
    }

    private func finish(_ deletions: [Deletion]) async {
        var failed: [(RecordingItem, Error)] = []
        for deletion in deletions {
            do {
                try await Task.detached(priority: .utility) {
                    guard let folder = deletion.item.folder else { return }
                    if let trash = deletion.trash {
                        try RecordingFiles.remove(trash, orPutBackAt: folder)
                    }
                    ThumbnailLoader.removeThumbnail(for: folder)
                }.value
                if let recording = recording(deletion.item.id) {
                    dataContext.delete(recording)
                    try dataContext.save()
                }
                deleting.remove(deletion.item.id)
            } catch let error {
                dataContext.rollback()
                failed.append((deletion.item, error))
            }
        }
        keep(failed)
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
    }

    private func keep(_ failed: [(RecordingItem, Error)]) {
        guard let (item, error) = failed.first else { return }
        deleting.subtract(failed.map { $0.0.id })
        let subject = failed.count == 1 ? "“\(item.title)”" : "\(failed.count) recordings"
        failure = "\(subject) could not be deleted. \(error.localizedDescription)"
        NotificationCenter.default.post(name: .sessionsChanged, object: nil)
    }

    // MARK: Core Data

    private func recordings() throws -> [Recording] {
        let request = NSFetchRequest<Recording>(entityName: "Recording")
        request.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]
        return try dataContext.fetch(request)
    }

    private func recording(_ id: NSManagedObjectID) -> Recording? {
        return (try? dataContext.existingObject(with: id)) as? Recording
    }
}

struct RecordingDetails {
    struct ExtraFile: Hashable {
        let name: String
        let size: Int64
    }

    let size: Int64
    let frames: Int
    let hasVideo: Bool
    let extraFiles: [ExtraFile]
}

/// The file work on the folder of a recording. Slow for thousands of files, so call it off the main thread.
enum RecordingFiles {
    static let pointCloudName = "pointcloud.ply"
    private static let extraNames = [pointCloudName, "mesh.ply", "README.md"]
    private static let trashPrefix = ".trash-"

    static func isTrash(_ folder: URL) -> Bool {
        return folder.lastPathComponent.hasPrefix(trashPrefix)
    }

    static func isDataset(_ folder: URL) -> Bool {
        return ["rgb.mp4", "odometry.csv"].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    /// True only if the file system says that nothing has this name. Any other error gives false.
    static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
    }

    /// Returns nil if the folder is already gone.
    static func moveToTrash(_ folder: URL, in documents: URL) throws -> URL? {
        if isMissing(folder) { return nil }
        let trash = documents.appendingPathComponent(trashPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: trash)
        return trash
    }

    static func remove(_ trash: URL, orPutBackAt folder: URL) throws {
        do {
            try FileManager.default.removeItem(at: trash)
        } catch let error {
            if isMissing(trash) { return }
            try? FileManager.default.moveItem(at: trash, to: folder)
            throw error
        }
    }

    static func creationDate(of folder: URL) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: folder.path)
        return attributes?[.creationDate] as? Date ?? Date()
    }

    /// The length of the video. A crash in the first seconds leaves a video that can't be read: the odometry then gives the length.
    static func duration(of folder: URL) async -> Double {
        let asset = AVURLAsset(url: folder.appendingPathComponent("rgb.mp4"))
        if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
            return duration
        }
        return odometryDuration(folder.appendingPathComponent("odometry.csv")) ?? 0
    }

    static func details(of folder: URL) -> RecordingDetails {
        let fileManager = FileManager.default
        let depth = try? fileManager.contentsOfDirectory(atPath: folder.appendingPathComponent("depth").path)
        let extraFiles = extraNames.compactMap { name -> RecordingDetails.ExtraFile? in
            let path = folder.appendingPathComponent(name).path
            guard let attributes = try? fileManager.attributesOfItem(atPath: path) else { return nil }
            return RecordingDetails.ExtraFile(name: name, size: (attributes[.size] as? NSNumber)?.int64Value ?? 0)
        }
        return RecordingDetails(
            size: StorageMonitor.directorySize(folder),
            frames: (depth ?? []).filter { $0.hasSuffix(".png") }.count,
            hasVideo: fileManager.fileExists(atPath: folder.appendingPathComponent("rgb.mp4").path),
            extraFiles: extraFiles
        )
    }

    /// Reads only the two ends of the file, which can have a hundred thousand lines.
    private static func odometryDuration(_ url: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let chunk: UInt64 = 4096
        guard let head = try? handle.read(upToCount: Int(chunk)),
              let end = try? handle.seekToEnd(),
              (try? handle.seek(toOffset: end > chunk ? end - chunk : 0)) != nil,
              let tail = try? handle.readToEnd() else { return nil }
        // The last piece is empty or a line that was cut, so it does not count.
        let firstRow = lines(head).dropFirst().first
        let lastRow = lines(tail).dropLast().last
        guard let first = firstRow.flatMap(timestamp), let last = lastRow.flatMap(timestamp), last > first else { return nil }
        return last - first
    }

    private static func lines(_ data: Data) -> [Substring] {
        return String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
    }

    private static func timestamp(_ line: Substring) -> Double? {
        return line.split(separator: ",").first.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }
}
