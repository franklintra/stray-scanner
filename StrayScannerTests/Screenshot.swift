import UIKit
import XCTest

/// Writes a PNG to the folder that CI uploads as the "screenshots" artifact.
/// CI sets TEST_RUNNER_SCREENSHOT_DIR, and xcodebuild passes it on as SCREENSHOT_DIR.
/// Without that variable, the PNG goes to the temporary folder of the simulator.
@discardableResult
func saveScreenshot(_ image: UIImage, name: String) throws -> URL {
    let folder: URL
    if let path = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"], !path.isEmpty {
        folder = URL(fileURLWithPath: path, isDirectory: true)
    } else {
        folder = FileManager.default.temporaryDirectory
    }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name).appendingPathExtension("png")
    try XCTUnwrap(image.pngData()).write(to: url)
    return url
}
