import UIKit
import XCTest

/// Writes a PNG to the folder that CI uploads as the "screenshots" artifact.
/// CI sets TEST_RUNNER_SCREENSHOT_DIR, and xcodebuild passes it on as SCREENSHOT_DIR.
/// Without that variable, the PNG goes to the temporary folder of the simulator.
@discardableResult
func saveScreenshot(_ image: UIImage, name: String) throws -> URL {
    let url = try artifactFolder().appendingPathComponent(name).appendingPathExtension("png")
    try XCTUnwrap(image.pngData()).write(to: url)
    return url
}

/// Copies a video to the same folder, to read it with other tools than those of Apple.
func saveVideo(_ video: URL, name: String) throws {
    let url = try artifactFolder().appendingPathComponent(name).appendingPathExtension("mp4")
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.copyItem(at: video, to: url)
}

private func artifactFolder() throws -> URL {
    let folder: URL
    if let path = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"], !path.isEmpty {
        folder = URL(fileURLWithPath: path, isDirectory: true)
    } else {
        folder = FileManager.default.temporaryDirectory
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}
