import SyncTesting
import XCTest
@testable import SyncCore

final class MergeTests: XCTestCase {
    private func stamp(_ wall: Int64, _ node: String = "a", _ counter: UInt16 = 0) -> HLC { HLC(wall: wall, counter: counter, node: node) }
    private func record(_ fields: [String: Stamped], seq: Int? = nil) -> EntityRecord {
        EntityRecord(id: "t1", kind: .task, projectID: "p1", fields: fields, serverSeq: seq)
    }
    private func field(_ value: String, _ stamp: HLC, prev: HLC? = nil) -> Stamped { Stamped(value: .string(value), stamp: stamp, prev: prev) }

    func testEditsToDifferentFieldsBothSurvive() {
        let mine = record([Field.title: field("Ship", stamp(10)), Field.notes: field("old", stamp(1))])
        let theirs = record([Field.title: field("Old", stamp(5, "b")), Field.notes: field("new", stamp(20, "b"))])
        let merged = mine.merging(theirs).record
        XCTAssertEqual(merged[Field.title]?.stringValue, "Ship")
        XCTAssertEqual(merged[Field.notes]?.stringValue, "new")
    }

    func testEqualWallAndCounterIsBrokenByNodeIDInBothOrders() {
        let x = record([Field.title: field("X", stamp(10, "a"))])
        let y = record([Field.title: field("Y", stamp(10, "b"))])
        XCTAssertEqual(x.merging(y).record[Field.title]?.stringValue, "Y")
        XCTAssertEqual(y.merging(x).record[Field.title]?.stringValue, "Y")
    }

    func testStaleIncomingChangesNothing() {
        let current = record([Field.title: field("New", stamp(10))])
        let outcome = current.merging(record([Field.title: field("Old", stamp(5))]))
        XCTAssertTrue(outcome.adopted.isEmpty)
        XCTAssertEqual(outcome.record, current)
    }

    func testMergeIsIdempotentCommutativeAndAssociative() {
        let a = record([Field.title: field("A", stamp(10, "a")), Field.notes: field("na", stamp(3, "a"))])
        let b = record([Field.title: field("B", stamp(12, "b")), Field.status: field("doing", stamp(4, "b"))])
        let c = record([Field.notes: field("nc", stamp(9, "c")), Field.status: field("done", stamp(2, "c"))])

        XCTAssertEqual(a.merging(a).record, a)
        XCTAssertEqual(a.merging(b).record.fields, b.merging(a).record.fields)
        XCTAssertEqual(a.merging(b).record.merging(c).record.fields, a.merging(b.merging(c).record).record.fields)
    }

    func testReplicasConvergeUnderShuffledAndDuplicatedDelivery() {
        var rng = SeededGenerator(seed: 7)
        let names = [Field.title, Field.notes, Field.status, Field.assignee, Field.position, Field.deleted]
        for _ in 0..<200 {
            // Unique stamps per update (distinct counters), so there is exactly one correct winner per field.
            let updates = (0..<12).map { i -> EntityRecord in
                let name = names[Int.random(in: 0..<names.count, using: &rng)]
                let wall = Int64.random(in: 1000..<1050, using: &rng)
                return record([name: field("\(name)-\(i)", stamp(wall, "n\(Int.random(in: 0..<4, using: &rng))", UInt16(i)))])
            }
            func apply(_ order: [EntityRecord]) -> [String: Stamped] {
                order.reduce(into: record([:])) { acc, update in acc = acc.merging(update).record }.fields
            }
            let shuffled = updates.shuffled(using: &rng)
            let duplicated = (shuffled + shuffled.prefix(5)).shuffled(using: &rng)
            let expected = apply(updates)
            XCTAssertEqual(apply(shuffled), expected)
            XCTAssertEqual(apply(duplicated), expected)
        }
    }

    func testMergeIgnoresPrevWhenChoosingAWinner() {
        let older = record([Field.title: field("older", stamp(5), prev: stamp(99))])
        let newer = record([Field.title: field("newer", stamp(10), prev: nil)])
        XCTAssertEqual(older.merging(newer).record[Field.title]?.stringValue, "newer")
    }

    func testServerSeqKeepsTheLargerValue() {
        let local = record([Field.title: field("x", stamp(1))], seq: 7)
        XCTAssertEqual(local.merging(record([Field.title: field("x", stamp(1))], seq: 3)).record.serverSeq, 7)
        XCTAssertEqual(local.merging(record([Field.title: field("x", stamp(1))], seq: 11)).record.serverSeq, 11)
    }
}
