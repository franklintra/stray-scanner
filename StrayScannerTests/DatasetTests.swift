import XCTest
@testable import StrayScanner

final class DatasetTests: XCTestCase {
    func testAppModuleIsVisible() {
        XCTAssertEqual(vertexData.count, 16)
    }
}
