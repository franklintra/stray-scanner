import UIKit
import XCTest
@testable import StrayScanner

final class RecordingListTests: XCTestCase {
    @MainActor
    func testNamedColorsExist() {
        for name in ["BackgroundColor", "TextColor", "LightColor", "DarkColor", "MediumGrey", "DangerColor"] {
            XCTAssertNotNil(UIColor(named: name), name)
        }
    }
}
