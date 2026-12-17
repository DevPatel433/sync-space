import SyncCore
import XCTest
@testable import SyncEngine

private func stamp(_ wall: Int64, _ node: String = "me", _ counter: UInt16 = 0) -> HLC { HLC(wall: wall, counter: counter, node: node) }
private func value(_ text: String, _ stamp: HLC, prev: HLC? = nil) -> Stamped { Stamped(value: .string(text), stamp: stamp, prev: prev) }

final class OutboxCoalescerTests: XCTestCase {
    private func mutation(_ id: String, record: String = "t1", _ fields: [String: Stamped]) -> Mutation {
        Mutation(id: id, recordID: record, kind: .task, projectID: "p", fields: fields)
    }

    func testASingleMutationPassesThroughUnchanged() {
        let m = mutation("m1", [Field.title: value("x", stamp(10))])
        let result = OutboxCoalescer.coalesce([m])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].wire, m)
        XCTAssertEqual(result[0].sourceIDs, ["m1"])
    }

    func testEditsToTheSameRecordMergeNewestPerFieldAndKeepEveryFieldTouched() {
        let result = OutboxCoalescer.coalesce([
            mutation("m1", [Field.title: value("first", stamp(10)), Field.notes: value("n", stamp(11))]),
            mutation("m2", [Field.title: value("second", stamp(20))]),
        ])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].wire.fields[Field.title]?.value, .string("second"))
        XCTAssertEqual(result[0].wire.fields[Field.notes]?.value, .string("n"))
        XCTAssertEqual(result[0].sourceIDs, ["m1", "m2"])
    }

    func testTheWireIDIsTheLastSourceIDSoANewerPatchIsNeverSwallowedByServerDeduplication() {
        let result = OutboxCoalescer.coalesce([mutation("m1", [Field.title: value("a", stamp(1))]), mutation("m2", [Field.title: value("b", stamp(2))])])
        XCTAssertEqual(result[0].wire.id, "m2")
    }

    func testTheSurvivingWriteKeepsTheEarliestPrevOfTheChain() {
        let base = stamp(5, "other")
        let result = OutboxCoalescer.coalesce([
            mutation("m1", [Field.title: value("a", stamp(10), prev: base)]),
            mutation("m2", [Field.title: value("b", stamp(20), prev: stamp(10))]),
            mutation("m3", [Field.title: value("c", stamp(30), prev: stamp(20))]),
        ])
        let title = result[0].wire.fields[Field.title]
        XCTAssertEqual(title?.value, .string("c"))
        XCTAssertEqual(title?.stamp, stamp(30))
        XCTAssertEqual(title?.prev, base, "other devices only ever saw `base`; intermediate local stamps must not look like unseen edits")
    }

    func testALaterQueuedMutationWithAnOlderStampDoesNotOverwrite() {
        let result = OutboxCoalescer.coalesce([mutation("m1", [Field.title: value("newer", stamp(20))]), mutation("m2", [Field.title: value("older", stamp(10))])])
        XCTAssertEqual(result[0].wire.fields[Field.title]?.value, .string("newer"))
    }

    func testDifferentRecordsStayInFirstSeenOrder() {
        let result = OutboxCoalescer.coalesce([
            mutation("m1", record: "t1", [Field.title: value("a", stamp(1))]),
            mutation("m2", record: "t2", [Field.title: value("b", stamp(2))]),
            mutation("m3", record: "t1", [Field.notes: value("c", stamp(3))]),
        ])
        XCTAssertEqual(result.map(\.wire.recordID), ["t1", "t2"], "a project must be pushed before the tasks that follow it")
        XCTAssertEqual(result[0].sourceIDs, ["m1", "m3"])
    }
}

final class ConflictDetectorTests: XCTestCase {
    private let silent: Set<String> = [Field.position, Field.deleted]
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func record(_ fields: [String: Stamped]) -> EntityRecord { EntityRecord(id: "t1", kind: .task, projectID: "p", fields: fields) }
    private func detect(local: EntityRecord?, incoming: EntityRecord, device: String = "me") -> [ConflictRecord] {
        ConflictDetector.detect(local: local, incoming: incoming, deviceID: device, ignoring: silent, detectedAt: now)
    }

    func testConcurrentEditByAnotherDeviceThatWinsIsReported() {
        let base = stamp(1, "me")
        let mine = record([Field.title: value("Mine", stamp(10, "me"), prev: base)])
        let theirs = record([Field.title: value("Theirs", stamp(20, "other"), prev: base)])
        let found = detect(local: mine, incoming: theirs)
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found[0].field, Field.title)
        XCTAssertEqual(found[0].localValue, .string("Mine"))
        XCTAssertEqual(found[0].remoteValue, .string("Theirs"))
        XCTAssertEqual(found[0].recordTitle, "Theirs", "the notice names the item as it now reads")
        XCTAssertEqual(found[0].id, "t1:title:\(stamp(20, "other"))")
    }

    func testASequentialEditOnTopOfMyValueIsAnOrdinaryUpdate() {
        let mine = record([Field.title: value("Mine", stamp(10, "me"))])
        let theirs = record([Field.title: value("Theirs", stamp(20, "other"), prev: stamp(10, "me"))])
        XCTAssertTrue(detect(local: mine, incoming: theirs).isEmpty, "they saw my value and chose to change it")
    }

    func testAValueIAdoptedFromSomeoneElseIsNotMineToLose() {
        let local = record([Field.title: value("Theirs v1", stamp(10, "other"))])
        let incoming = record([Field.title: value("Theirs v2", stamp(20, "third"))])
        XCTAssertTrue(detect(local: local, incoming: incoming).isEmpty)
    }

    func testAnOlderRemoteWriteLosesTheMergeAndIsNotReported() {
        let mine = record([Field.title: value("Mine", stamp(20, "me"))])
        let theirs = record([Field.title: value("Theirs", stamp(10, "other"))])
        XCTAssertTrue(detect(local: mine, incoming: theirs).isEmpty)
    }

    func testTwoPeopleTypingTheSameThingIsNotWorthAnAlert() {
        let mine = record([Field.title: value("Same", stamp(10, "me"))])
        let theirs = record([Field.title: value("Same", stamp(20, "other"))])
        XCTAssertTrue(detect(local: mine, incoming: theirs).isEmpty)
    }

    func testOrderingAndTombstoneFieldsNeverRaiseNotices() {
        let mine = record([Field.position: value("a", stamp(10, "me")), Field.deleted: Stamped(value: .bool(false), stamp: stamp(10, "me"))])
        let theirs = record([Field.position: value("b", stamp(20, "other")), Field.deleted: Stamped(value: .bool(true), stamp: stamp(20, "other"))])
        XCTAssertTrue(detect(local: mine, incoming: theirs).isEmpty)
    }

    func testABrandNewRecordCannotConflictWithAnything() {
        XCTAssertTrue(detect(local: nil, incoming: record([Field.title: value("x", stamp(1, "other"))])).isEmpty)
    }

    func testEchoOfMyOwnWriteIsIgnored() {
        let mine = record([Field.title: value("Mine", stamp(10, "me"))])
        XCTAssertTrue(detect(local: mine, incoming: mine).isEmpty)
    }

    func testEachConflictingFieldIsReportedSeparately() {
        let base = stamp(1, "me")
        let mine = record([Field.title: value("A", stamp(10, "me"), prev: base), Field.notes: value("A notes", stamp(11, "me"), prev: base)])
        let theirs = record([Field.title: value("B", stamp(20, "o"), prev: base), Field.notes: value("B notes", stamp(21, "o"), prev: base)])
        XCTAssertEqual(detect(local: mine, incoming: theirs).map(\.field), [Field.notes, Field.title], "sorted by field name for stable output")
    }
}
