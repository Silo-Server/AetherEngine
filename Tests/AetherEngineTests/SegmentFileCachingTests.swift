import XCTest
@testable import AetherEngine

final class SegmentFileCachingTests: XCTestCase {
    func testOnlySegmentsWellAheadOfThePlayheadSkipTheCache() {
        XCTAssertFalse(SegmentFileCaching.bypassesCache(writing: 100, target: 100))
        XCTAssertFalse(SegmentFileCaching.bypassesCache(writing: 103, target: 100))
        XCTAssertTrue(SegmentFileCaching.bypassesCache(writing: 104, target: 100))
        XCTAssertFalse(SegmentFileCaching.bypassesCache(writing: 90, target: 100), "Refilling behind the playhead")
    }

    func testAStartKeepsItsSegmentsInMemoryUntilThePlayerAsks() {
        XCTAssertFalse(SegmentFileCaching.bypassesCache(writing: 600, target: -1))
    }
}
