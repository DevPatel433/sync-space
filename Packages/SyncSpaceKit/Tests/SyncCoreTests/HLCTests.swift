import XCTest
@testable import SyncCore

final class HLCTests: XCTestCase {
    func testDescriptionIsFixedWidthAndRoundTrips() {
        let hlc = HLC(wall: 1_700_000_000_000, counter: 0x1f, node: "dev-1")
        XCTAssertEqual(hlc.description, "001700000000000-001f-dev-1")
        XCTAssertEqual(HLC(hlc.description), hlc, "node ids may contain dashes (UUIDs do)")
    }

    func testRejectsMalformedStamps() {
        let bad = ["", "abc", "1-2-3", "001700000000000-zzzz-n", "001700000000000-001f-", "00170000000000a-001f-n", "001700000000000-1f-n"]
        for string in bad { XCTAssertNil(HLC(string), "'\(string)' should not parse") }
    }

    func testStringOrderMatchesTypedOrder() {
        let stamps = [
            HLC(wall: 5, counter: 0, node: "b"), HLC(wall: 5, counter: 0, node: "a"), HLC(wall: 5, counter: 255, node: "a"),
            HLC(wall: 4, counter: 65_535, node: "z"), HLC(wall: 1_700_000_000_000, counter: 0, node: "a"), HLC(wall: 10, counter: 1, node: "a"),
        ]
        XCTAssertEqual(stamps.sorted().map(\.description), stamps.map(\.description).sorted(),
                       "The server and SQL compare stamps as plain strings, so both orders must agree")
    }

    func testTickIsStrictlyMonotonicWhenWallClockStallsOrGoesBackwards() {
        var clock = HLClock(node: "a")
        let first = clock.tick(physicalMillis: 1000)
        let sameMillisecond = clock.tick(physicalMillis: 1000)
        let clockWentBackwards = clock.tick(physicalMillis: 500)
        XCTAssertLessThan(first, sameMillisecond)
        XCTAssertLessThan(sameMillisecond, clockWentBackwards)
    }

    func testObserveMakesLaterLocalWritesSortAfterTheRemoteStamp() {
        var clock = HLClock(node: "a")
        let remote = HLC(wall: 5000, counter: 7, node: "b")
        clock.observe(remote, physicalMillis: 1000)
        XCTAssertGreaterThan(clock.tick(physicalMillis: 1000), remote)
    }

    func testObserveWithBothClocksAtSameWallTakesTheLargerCounter() {
        var clock = HLClock(node: "a", restoring: HLC(wall: 5000, counter: 3, node: "a"))
        clock.observe(HLC(wall: 5000, counter: 9, node: "b"), physicalMillis: 100)
        XCTAssertEqual(clock.latest.wall, 5000)
        XCTAssertEqual(clock.latest.counter, 10)
    }

    func testRestoringKeepsStampsMonotonicAcrossRelaunchEvenIfDeviceClockMovedBack() {
        let last = HLC(wall: 9000, counter: 3, node: "a")
        var clock = HLClock(node: "a", restoring: last)
        XCTAssertGreaterThan(clock.tick(physicalMillis: 1000), last)
    }

    func testCounterOverflowBorrowsTheNextMillisecondInsteadOfTrapping() {
        var clock = HLClock(node: "a", restoring: HLC(wall: 1000, counter: .max, node: "a"))
        let next = clock.tick(physicalMillis: 1000)
        XCTAssertEqual(next.wall, 1001)
        XCTAssertEqual(next.counter, 0)
    }

    func testCodableUsesTheWireString() throws {
        let hlc = HLC(wall: 42, counter: 1, node: "n")
        let data = try JSONEncoder().encode([hlc])
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"["000000000000042-0001-n"]"#)
        XCTAssertEqual(try JSONDecoder().decode([HLC].self, from: data), [hlc])
        XCTAssertThrowsError(try JSONDecoder().decode([HLC].self, from: Data(#"["nope"]"#.utf8)))
    }
}
