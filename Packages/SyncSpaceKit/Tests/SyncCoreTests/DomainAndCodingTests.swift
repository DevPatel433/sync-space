import XCTest
@testable import SyncCore

final class DomainAndCodingTests: XCTestCase {
    private let t = HLC(wall: 1000, counter: 0, node: "a")
    private func task(_ fields: [String: FieldValue]) -> EntityRecord {
        EntityRecord(id: "t1", kind: .task, projectID: "p1", fields: fields.mapValues { Stamped(value: $0, stamp: t) })
    }

    // MARK: Domain mapping

    func testTaskItemMapsAllFieldsAndAppliesDefaults() throws {
        let full = try XCTUnwrap(TaskItem(record: task([
            Field.title: .string("Write docs"), Field.position: .string("V"), Field.notes: .string("n"), Field.status: .string("doing"),
            Field.assignee: .string("bob"), Field.priority: .int(2), Field.dueDate: .double(1_800_000_000),
        ])))
        XCTAssertEqual(full.title, "Write docs")
        XCTAssertEqual(full.status, .doing)
        XCTAssertEqual(full.assigneeID, "bob")
        XCTAssertEqual(full.priority, .high)
        XCTAssertEqual(full.dueDate, Date(timeIntervalSince1970: 1_800_000_000))

        let minimal = try XCTUnwrap(TaskItem(record: task([Field.title: .string("x"), Field.position: .string("V")])))
        XCTAssertEqual(minimal.status, .todo)
        XCTAssertEqual(minimal.priority, .normal)
        XCTAssertEqual(minimal.notes, "")
        XCTAssertNil(minimal.assigneeID)
    }

    func testTombstonedAndIncompleteRecordsAreNotShown() {
        XCTAssertNil(TaskItem(record: task([Field.title: .string("x"), Field.position: .string("V"), Field.deleted: .bool(true)])))
        XCTAssertNil(TaskItem(record: task([Field.title: .string("x")])), "a record whose fields have not all arrived yet must not render half-built")
        XCTAssertNil(TaskItem(record: task([Field.position: .string("V")])))
    }

    func testRestoringATombstoneBringsTheTaskBack() throws {
        var record = task([Field.title: .string("x"), Field.position: .string("V"), Field.deleted: .bool(true)])
        record.fields[Field.deleted] = Stamped(value: .bool(false), stamp: HLC(wall: 2000, counter: 0, node: "a"))
        XCTAssertNotNil(TaskItem(record: record))
    }

    func testProjectMapping() throws {
        let record = EntityRecord(id: "p1", kind: .project, projectID: "p1", fields: [
            Field.name: Stamped(value: .string("Launch"), stamp: t), Field.archived: Stamped(value: .bool(true), stamp: t),
        ])
        let project = try XCTUnwrap(Project(record: record, hasPendingChanges: true))
        XCTAssertEqual(project.name, "Launch")
        XCTAssertTrue(project.isArchived)
        XCTAssertTrue(project.hasPendingChanges)
        XCTAssertNil(Project(record: task([Field.title: .string("x")])), "a task is not a project")
    }

    func testColumnOrderUsesIDToBreakEqualPositionsDeterministically() {
        let a = TaskItem(id: "a", projectID: "p", title: "A", position: "V")
        let b = TaskItem(id: "b", projectID: "p", title: "B", position: "V")
        XCTAssertEqual([b, a].sorted(by: TaskItem.columnOrder).map(\.id), ["a", "b"])
        XCTAssertEqual([a, b].sorted(by: TaskItem.columnOrder).map(\.id), ["a", "b"])
    }

    // MARK: Numeric equality (the due-date round trip)

    func testIntAndDoubleCompareByNumericValue() {
        XCTAssertEqual(FieldValue.double(1_800_000_000), FieldValue.int(1_800_000_000))
        XCTAssertNotEqual(FieldValue.double(1.5), FieldValue.int(1))
        XCTAssertEqual(Set([FieldValue.double(2), FieldValue.int(2)]).count, 1, "equal values must hash equally")
        XCTAssertNotEqual(FieldValue.string("2"), FieldValue.int(2))
    }

    func testADueDateSurvivesAJSONRoundTripAsTheSameValue() throws {
        let original = FieldValue.double(Date(timeIntervalSince1970: 1_800_000_000).timeIntervalSince1970)
        let data = try JSONEncoder().encode([original])
        let decoded = try JSONDecoder().decode([FieldValue].self, from: data)
        XCTAssertEqual(decoded, [original], "otherwise re-saving an unchanged due date queues a pointless mutation")
    }

    // MARK: Wire format (must match backend/src/server.js)

    func testFieldValueRoundTripsEveryScalarKind() throws {
        let values: [FieldValue] = [.null, .bool(true), .bool(false), .int(3), .double(2.5), .string("héllo")]
        XCTAssertEqual(try JSONDecoder().decode([FieldValue].self, from: JSONEncoder().encode(values)), values)
    }

    func testDecodesARecordExactlyAsTheServerSendsIt() throws {
        let json = """
        {"records":[{"id":"t1","kind":"task","projectId":"p1","seq":7,"fields":{
          "title":{"value":"Ship","stamp":"000000000001000-0001-a","prev":"000000000000900-0000-a"},
          "notes":{"value":"","stamp":"000000000001000-0002-a"}}}],"cursor":7,"hasMore":false}
        """
        let page = try JSONDecoder().decode(PullResponse.self, from: Data(json.utf8))
        let record = try XCTUnwrap(page.records.first)
        XCTAssertEqual(record.projectID, "p1")
        XCTAssertEqual(record.serverSeq, 7)
        XCTAssertEqual(record.fields[Field.title]?.prev, HLC(wall: 900, counter: 0, node: "a"))
        XCTAssertNil(record.fields[Field.notes]?.prev)
        XCTAssertEqual(page.cursor, 7)
        XCTAssertFalse(page.hasMore)
    }

    func testEncodesAMutationWithTheServersKeysAndWithoutLocalBookkeeping() throws {
        let mutation = Mutation(id: "m1", recordID: "t1", kind: .task, projectID: "p1",
                                fields: [Field.title: Stamped(value: .string("x"), stamp: t, prev: nil)], createdAt: Date())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(mutation)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["id", "recordId", "kind", "projectId", "fields"])
        XCTAssertEqual(object["recordId"] as? String, "t1")
        let title = try XCTUnwrap((object["fields"] as? [String: Any])?[Field.title] as? [String: Any])
        XCTAssertNil(title["prev"], "nil prev is omitted rather than sent as null")
    }
}
