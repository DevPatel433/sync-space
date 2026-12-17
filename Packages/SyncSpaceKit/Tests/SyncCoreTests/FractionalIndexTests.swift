import SyncTesting
import XCTest
@testable import SyncCore

final class FractionalIndexTests: XCTestCase {
    /// The same vectors are asserted in `backend/test/core.test.js`; if one port changes behaviour, one suite fails.
    func testKnownVectorsMatchTheJavaScriptImplementation() throws {
        XCTAssertEqual(try FractionalIndex.between(nil, nil), "V")
        XCTAssertEqual(try FractionalIndex.between("a", nil), "n")
        XCTAssertEqual(try FractionalIndex.between("a", "c"), "b")
        XCTAssertEqual(try FractionalIndex.between("a", "b"), "aV")
        XCTAssertEqual(try FractionalIndex.between(nil, "V"), "G")
        XCTAssertEqual(try FractionalIndex.between("V", "a"), "Y")
    }

    func testPrependAppendAndInsertKeepStrictOrder() throws {
        let first = try FractionalIndex.between(nil, nil)
        let after = try FractionalIndex.between(first, nil)
        let before = try FractionalIndex.between(nil, first)
        let middle = try FractionalIndex.between(first, after)
        XCTAssertLessThan(before, first)
        XCTAssertLessThan(first, middle)
        XCTAssertLessThan(middle, after)
    }

    func testTwoThousandRandomInsertionsStayStrictlyOrderedAndNeverEndInZero() throws {
        var rng = SeededGenerator(seed: 42)
        var keys: [String] = []
        for _ in 0..<2000 {
            let index = Int.random(in: 0...keys.count, using: &rng)
            let lower = index == 0 ? nil : keys[index - 1]
            let upper = index == keys.count ? nil : keys[index]
            let key = try FractionalIndex.between(lower, upper)
            XCTAssertFalse(key.hasSuffix("0"))
            keys.insert(key, at: index)
        }
        for i in 1..<keys.count { XCTAssertLessThan(keys[i - 1], keys[i]) }
    }

    func testRepeatedInsertionAtTheSameSpotStaysValid() throws {
        var lower = try FractionalIndex.between(nil, nil)
        let upper = try FractionalIndex.between(lower, nil)
        for _ in 0..<200 {
            let key = try FractionalIndex.between(lower, upper)
            XCTAssertLessThan(lower, key)
            XCTAssertLessThan(key, upper)
            lower = key
        }
    }

    func testInitialKeysAreAscendingAndUnique() throws {
        let keys = try FractionalIndex.initialKeys(count: 50)
        XCTAssertEqual(keys.count, 50)
        XCTAssertEqual(keys, keys.sorted())
        XCTAssertEqual(Set(keys).count, 50)
    }

    func testRejectsInvalidKeysAndInvertedBounds() {
        XCTAssertThrowsError(try FractionalIndex.between("a0", nil)) { XCTAssertEqual($0 as? FractionalIndex.IndexError, .invalidKey("a0")) }
        XCTAssertThrowsError(try FractionalIndex.between("", nil))
        XCTAssertThrowsError(try FractionalIndex.between("a-b", nil))
        XCTAssertThrowsError(try FractionalIndex.between("b", "a")) { XCTAssertEqual($0 as? FractionalIndex.IndexError, .outOfOrder(lower: "b", upper: "a")) }
        XCTAssertThrowsError(try FractionalIndex.between("a", "a"))
    }
}
