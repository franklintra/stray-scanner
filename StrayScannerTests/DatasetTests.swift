import ARKit
import Metal
import XCTest
@testable import StrayScanner

final class DatasetTests: XCTestCase {
    func testProbe() {
        let device = MTLCreateSystemDefaultDevice()
        print("PROBE metal", device?.name ?? "none", "library", device?.makeDefaultLibrary()?.functionNames ?? [], "apple7", device?.supportsFamily(.apple7) ?? false, "ar", ARWorldTrackingConfiguration.isSupported)
    }

    func testAppModuleIsVisible() {
        XCTAssertEqual(vertexData.count, 16)
    }
}
