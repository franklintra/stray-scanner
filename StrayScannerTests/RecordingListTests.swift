import AVFoundation
import CoreData
import SwiftUI
import UIKit
import XCTest
@testable import StrayScanner

@MainActor
final class RecordingListTests: XCTestCase {
    func testNamedColorsExist() {
        for name in ["BackgroundColor", "TextColor", "LightColor", "DarkColor", "MediumGrey", "DangerColor"] {
            XCTAssertNotNil(UIColor(named: name), name)
        }
    }

    // MARK: Deletion

    func testDeleteRemovesFolderAndEntry() async throws {
        let (daemon, context) = try makeDaemon()
        let folder = try makeDataset("aaaa", in: daemon.documents)
        let kept = try makeDataset("bbbb", in: daemon.documents)
        let recording = try addEntry("aaaa", to: context)
        try addEntry("bbbb", to: context)

        let renamed = await daemon.delete([recording.objectID])
        XCTAssertTrue(renamed)
        XCTAssertFalse(exists(folder), "The folder has its trash name when delete returns.")
        XCTAssertEqual(try folderNames(daemon.items()), ["bbbb"])

        await daemon.removal?.value
        XCTAssertEqual(try entries(context).count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: daemon.documents.path), ["bbbb"])
        XCTAssertTrue(exists(kept))
        XCTAssertNil(daemon.failure)
    }

    func testFailedDeletionKeepsTheEntryAndTellsTheUser() async throws {
        let (daemon, context) = try makeDaemon()
        let folder = try makeDataset("aaaa", in: daemon.documents)
        let recording = try addEntry("aaaa", to: context, name: "Kitchen")
        try setPermissions(0o555, of: daemon.documents)
        defer { try? setPermissions(0o755, of: daemon.documents) }

        let renamed = await daemon.delete([recording.objectID])
        await daemon.removal?.value
        XCTAssertFalse(renamed)
        XCTAssertTrue(exists(folder))
        XCTAssertEqual(try folderNames(daemon.items()), ["aaaa"])
        XCTAssertTrue(try XCTUnwrap(daemon.failure).contains("Kitchen"))
    }

    func testDeletionNeverTargetsTheDocumentsFolder() async throws {
        let (daemon, context) = try makeDaemon()
        try makeDataset("aaaa", in: daemon.documents)
        let broken = try addEntry("aaaa", to: context)
        broken.rgbFilePath = "rgb.mp4"
        try context.save()

        await daemon.delete([broken.objectID])
        await daemon.removal?.value
        XCTAssertTrue(exists(daemon.documents.appendingPathComponent("aaaa")))
        XCTAssertEqual(try entries(context).count, 0)
    }

    // MARK: Launch

    func testInterruptedDeletionIsFinished() async throws {
        let (daemon, context) = try makeDaemon()
        let folder = try makeDataset("aaaa", in: daemon.documents)
        try addEntry("aaaa", to: context)
        let trash = try XCTUnwrap(RecordingFiles.moveToTrash(folder, in: daemon.documents))
        XCTAssertTrue(exists(trash))

        await daemon.start().value
        XCTAssertFalse(exists(trash))
        XCTAssertEqual(try entries(context).count, 0, "The trash folder must not come back as an orphan.")
    }

    func testOrphanIsRestoredOnce() async throws {
        let (daemon, context) = try makeDaemon()
        let folder = try makeDataset("aaaa", in: daemon.documents)
        try await writeVideo(to: folder.appendingPathComponent("rgb.mp4"), seconds: 3, color: .systemTeal)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.creationDate: date], ofItemAtPath: folder.path)
        let other = daemon.documents.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        await daemon.start().value
        await daemon.start().value
        let recordings = try entries(context)
        XCTAssertEqual(recordings.count, 1)
        let item = try XCTUnwrap(daemon.items().first)
        XCTAssertEqual(item.folder?.lastPathComponent, "aaaa")
        XCTAssertEqual(item.duration, 3, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(item.createdAt).timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 1)
        XCTAssertNil(item.customName)
        XCTAssertTrue(exists(other))
    }

    func testOrphanWithABrokenVideoGetsTheDurationOfTheOdometry() async throws {
        let (daemon, _) = try makeDaemon()
        try makeDataset("aaaa", in: daemon.documents, rows: 1_000)
        await daemon.start().value
        XCTAssertEqual(try XCTUnwrap(daemon.items().first).duration, 99.9, accuracy: 0.001)
    }

    func testEntryIsRemovedOnlyWhenItsFolderIsReallyGone() throws {
        let (daemon, context) = try makeDaemon()
        let folder = try makeDataset("aaaa", in: daemon.documents)
        try addEntry("aaaa", to: context)

        try setPermissions(0o000, of: daemon.documents)
        daemon.removeDeletedEntries()
        try setPermissions(0o755, of: daemon.documents)
        XCTAssertEqual(try entries(context).count, 1)

        try FileManager.default.removeItem(at: folder)
        daemon.removeDeletedEntries()
        XCTAssertEqual(try entries(context).count, 0)
    }

    // MARK: Text

    func testRename() throws {
        let (daemon, context) = try makeDaemon()
        let id = try addEntry("aaaa", to: context).objectID
        XCTAssertEqual(daemon.item(id)?.title, daemon.item(id)?.dateText)
        daemon.rename(id, to: "  Kitchen ")
        XCTAssertEqual(daemon.item(id)?.title, "Kitchen")
        daemon.rename(id, to: " ")
        XCTAssertNil(try XCTUnwrap(daemon.item(id)).customName)
    }

    func testDefaultNames() {
        for name in ["Recording 0", "Recording 12", "Recording", ""] {
            XCTAssertTrue(Recording.isDefaultName(name), name)
        }
        for name in ["Kitchen", "Recording room", "Recording 2 kitchen", "My Recording 2"] {
            XCTAssertFalse(Recording.isDefaultName(name), name)
        }
    }

    func testDurationAndSize() {
        XCTAssertEqual(RecordingFormat.duration(0), "0:00")
        XCTAssertEqual(RecordingFormat.duration(59.6), "1:00")
        XCTAssertEqual(RecordingFormat.duration(75.2), "1:15")
        XCTAssertEqual(RecordingFormat.duration(3_725), "62:05")
        XCTAssertEqual(RecordingFormat.duration(.nan), "0:00")
        XCTAssertTrue(RecordingFormat.size(1_500_000_000).hasSuffix("GB"))
        XCTAssertTrue(RecordingFormat.size(2_000_000).hasPrefix("2"))
    }

    // MARK: Export

    func testExportFileName() throws {
        let parts = DateComponents(year: 2027, month: 1, day: 31, hour: 14, minute: 5)
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: parts))
        XCTAssertEqual(RecordingFormat.fileName(customName: nil, date: date), "Scan_2027-01-31_14-05")
        XCTAssertEqual(RecordingFormat.fileName(customName: "Chambre d'été / 1", date: date), "Chambre-d-ete-1_2027-01-31_14-05")
        XCTAssertEqual(RecordingFormat.fileName(customName: "../..", date: nil), "Scan")
    }

    func testArchiveIsCreated() async throws {
        let folder = try makeDataset("aaaa", in: makeTemporaryFolder())
        let archive = try await ShareUtility.createArchive(of: folder, named: "Kitchen", freeBytes: { nil })
        defer { try? FileManager.default.removeItem(at: archive) }
        XCTAssertEqual(archive.lastPathComponent, "Kitchen.zip")
        XCTAssertEqual(try Data(contentsOf: archive).prefix(2), Data("PK".utf8))
        XCTAssertTrue(ShareUtility.leftovers().contains { $0.lastPathComponent == "Kitchen.zip" })
        XCTAssertTrue(exists(folder))
    }

    func testArchiveNeedsFreeSpace() async throws {
        let folder = try makeDataset("aaaa", in: makeTemporaryFolder())
        do {
            _ = try await ShareUtility.createArchive(of: folder, named: "Full", freeBytes: { 1_000 })
            XCTFail("The export must stop.")
        } catch let error as ShareError {
            guard case .notEnoughSpace(let needed, let free) = error else { return XCTFail("\(error)") }
            XCTAssertGreaterThan(needed, 100_000_000)
            XCTAssertEqual(free, 1_000)
        }
    }

    func testCancelledArchiveLeavesNoFile() async throws {
        let folder = try makeDataset("aaaa", in: makeTemporaryFolder())
        let task = Task { try await ShareUtility.createArchive(of: folder, named: "Cancelled", freeBytes: { nil }) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("The export must stop.")
        } catch is CancellationError {
            XCTAssertFalse(exists(ShareUtility.exportFolder.appendingPathComponent("Cancelled.zip")))
        }
    }

    // MARK: Pictures

    func testPicturesOfTheScreens() async throws {
        let (daemon, context) = try makeDaemon()
        let samples: [(String, String, Double, UIColor)] = [
            ("sample1", "Kitchen", 184, .systemOrange),
            ("sample2", "Recording 1", 75, .systemTeal),
            ("sample3", "Living room", 412, .systemIndigo),
        ]
        for (index, (folderName, name, duration, color)) in samples.enumerated() {
            let folder = try makeDataset(folderName, in: daemon.documents, rows: 40)
            try await writeVideo(to: folder.appendingPathComponent("rgb.mp4"), seconds: 2, color: color)
            for extra in ["pointcloud.ply", "mesh.ply", "README.md"] {
                try Data(count: 250_000).write(to: folder.appendingPathComponent(extra))
            }
            let recording = try addEntry(folderName, to: context, name: name)
            recording.duration = duration
            recording.createdAt = Date(timeIntervalSince1970: 1_798_800_000 - Double(index) * 90_000)
            ThumbnailLoader.removeThumbnail(for: folder)
        }
        try context.save()

        try await savePicture(of: SessionList(daemon: daemon), name: "recording-list")
        let item = try XCTUnwrap(daemon.items().first)
        let thumbnail = await ThumbnailLoader.thumbnail(for: try XCTUnwrap(item.folder))
        let size = try XCTUnwrap(thumbnail).size
        XCTAssertGreaterThan(size.height, size.width, "The thumbnail is upright.")

        try await savePicture(of: NavigationStack { SessionDetailView(item: item, daemon: daemon) }, name: "recording-detail")
        try await savePicture(of: InformationView(), name: "information")
    }

    // MARK: Helpers

    private func makeDaemon() throws -> (AppDaemon, NSManagedObjectContext) {
        // The model of the app: a second copy would claim the Recording class twice.
        let delegate = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        let container = NSPersistentContainer(
            name: "Stray_Scanner",
            managedObjectModel: delegate.persistentContainer.managedObjectModel
        )
        let description = NSPersistentStoreDescription()
        description.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let error = loadError { throw error }
        // A context does not keep its container alive, but it keeps the store coordinator.
        let context = container.viewContext
        return (AppDaemon(dataContext: context, documents: try makeTemporaryFolder()), context)
    }

    private func makeTemporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("list-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    /// The video is not a real one, as after a crash.
    @discardableResult
    private func makeDataset(_ name: String, in documents: URL, rows: Int = 3) throws -> URL {
        let folder = documents.appendingPathComponent(name, isDirectory: true)
        let depth = folder.appendingPathComponent("depth", isDirectory: true)
        try FileManager.default.createDirectory(at: depth, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: folder.appendingPathComponent("rgb.mp4"))
        var csv = "timestamp, frame, x, y, z\n"
        for row in 0..<rows {
            csv += String(format: "%.3f, %06d, 0.0, 0.0, 0.0\n", 5_000 + Double(row) / 10, row)
        }
        try Data(csv.utf8).write(to: folder.appendingPathComponent("odometry.csv"))
        for frame in 0..<min(rows, 40) {
            try Data("depth".utf8).write(to: depth.appendingPathComponent(String(format: "%06d.png", frame)))
        }
        return folder
    }

    @discardableResult
    private func addEntry(_ folder: String, to context: NSManagedObjectContext, name: String = "Recording 0") throws -> Recording {
        let recording = try XCTUnwrap(NSEntityDescription.insertNewObject(forEntityName: "Recording", into: context) as? Recording)
        recording.id = UUID()
        recording.name = name
        recording.createdAt = Date()
        recording.duration = 12
        recording.rgbFilePath = folder + "/rgb.mp4"
        recording.depthFilePath = folder + "/depth"
        try context.save()
        return recording
    }

    private func entries(_ context: NSManagedObjectContext) throws -> [Recording] {
        return try context.fetch(NSFetchRequest<Recording>(entityName: "Recording"))
    }

    private func folderNames(_ items: [RecordingItem]) -> [String] {
        return items.compactMap { $0.folder?.lastPathComponent }
    }

    private func exists(_ url: URL) -> Bool {
        return FileManager.default.fileExists(atPath: url.path)
    }

    private func setPermissions(_ permissions: Int, of folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: folder.path)
    }

    /// One frame each second, with a white bar on the left side, which is the top side of an upright phone.
    private func writeVideo(to url: URL, seconds: Int, color: UIColor) async throws {
        try? FileManager.default.removeItem(at: url)
        let (width, height) = (640, 480)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        var created: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let canvas = try XCTUnwrap(CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        canvas.setFillColor(color.cgColor)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        canvas.setFillColor(UIColor.white.cgColor)
        canvas.fill(CGRect(x: 40, y: 40, width: 80, height: 400))
        CVPixelBufferUnlockBaseAddress(buffer, [])

        for second in 0..<seconds {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(second), timescale: 1)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    private func savePicture<Screen: View>(of screen: Screen, name: String) async throws {
        var scene: UIWindowScene?
        for _ in 0..<50 where scene == nil {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene == nil { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let window = UIWindow(windowScene: try XCTUnwrap(scene))
        window.rootViewController = UIHostingController(rootView: screen)
        window.makeKeyAndVisible()
        // The thumbnails, the sizes and the animations need a moment.
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        try saveScreenshot(image, name: name)
    }
}
