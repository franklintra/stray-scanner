import UIKit
import XCTest
@testable import StrayScanner

final class CoverageTests: XCTestCase {
    func testScreenshotIsSaved() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemGreen.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let url = try saveScreenshot(image, name: "screenshot-check")
        XCTAssertNotNil(UIImage(contentsOfFile: url.path))
    }
}
