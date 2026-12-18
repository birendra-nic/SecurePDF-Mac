import XCTest
@testable import SecurePDF

final class PublicationSmokeTests: XCTestCase {
    func testPageRangesValidateWithoutRuntimeOrFixtures() throws {
        XCTAssertEqual(try PageRanges.parse(" 1-3, 2, 5 ", count: 5), [1, 2, 3, 5])
        for invalid in ["", "0", "-1", "3-1", "6", "1,wrong"] {
            XCTAssertThrowsError(try PageRanges.parse(invalid, count: 5))
        }
    }
}
