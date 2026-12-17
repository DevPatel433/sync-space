import Foundation
import SwiftData
import SyncCore
import SyncTesting
import XCTest
@testable import Persistence

/// The behaviour every `LocalStore` must have. `InMemoryStore` is the reference; `SwiftDataStore` must match it,
/// otherwise engine tests (which run on the in-memory one) would be proving something about a different system.
class StoreContractTests: XCTestCase {
    /// The abstract base itself is not run; each concrete subclass runs the inherited tests.
    override class var defaultTestSuite: XCTestSuite {
        self == StoreContractTests.self ? XCTestSuite(name: "StoreContractTests (abstract)") : super.defaultTestSuite
    }

    func makeStore() throws -> LocalStore { fatalError("Subclasses provide the store under test") }

    // MARK: Fixtures

    func stamp(_ wall: Int64, _ node: String = "n") -> HLC { HLC(wall: wall, counter: 0, node: node) }
    func record(_ id: String, project: String = "p1", kind: EntityKind = .task, _ fields: [String: Stamped]) -> EntityRecord {
        EntityRecord(id: id, kind: kind, projectID: project, fields: fields)
    }
    func field(_ text: String, _ wall: Int64, prev: HLC? = nil) -> Stamped { Stamped(value: .string(text), stamp: stamp(wall), prev: prev) }
    func mutation(_ id: String, record: String = "t1") -> Mutation {
        Mutation(id: id, recordID: record, kind: .task, projectID: "p1", fields: [Field.title: field(id, 1)], createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }
    func conflict(_ id: String = "c1") -> ConflictRecord {
        ConflictRecord(id: id, recordID: "t1", projectID: "p1", field: Field.title, localValue: .string("mine"), remoteValue: .string("theirs"),
                       remoteStamp: stamp(20, "other"), detectedAt: Date(timeIntervalSince1970: 1_800_000_000), recordTitle: "Theirs")
    }

    // MARK: Records

    func testAnEmptyStoreReportsDefaults() async throws {
        let store = try makeStore()
        let cursor = try await store.cursor()
        let clock = try await store.clockState()
        let pending = try await store.pendingMutations()
        let missing = try await store.record(id: "nope")
        XCTAssertEqual(cursor, 0)
        XCTAssertNil(clock)
        XCTAssertTrue(pending.isEmpty)
        XCTAssertNil(missing)
    }

    func testUpsertCreatesThenMergesFieldsByStampInsideTheStore() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(upsertRecords: [record("t1", [Field.title: field("A", 10), Field.notes: field("n", 10)])]))
        // A stale write to `title` and a fresh one to `notes`: the store, not the caller, decides per field.
        try await store.apply(StoreBatch(upsertRecords: [record("t1", [Field.title: field("stale", 5), Field.notes: field("n2", 20)])]))

        let stored = try await store.record(id: "t1")
        XCTAssertEqual(stored?[Field.title]?.stringValue, "A")
        XCTAssertEqual(stored?[Field.notes]?.stringValue, "n2")
    }

    func testEveryFieldKindAndTheCausalityStampRoundTrip() async throws {
        let store = try makeStore()
        let fields: [String: Stamped] = [
            "s": Stamped(value: .string("héllo"), stamp: stamp(1), prev: stamp(0)),
            "i": Stamped(value: .int(3), stamp: stamp(2)),
            "d": Stamped(value: .double(2.5), stamp: stamp(3)),
            "b": Stamped(value: .bool(true), stamp: stamp(4)),
            "n": Stamped(value: .null, stamp: stamp(5)),
        ]
        var original = record("t1", fields)
        original.serverSeq = 9
        try await store.apply(StoreBatch(upsertRecords: [original]))
        let stored = try await store.record(id: "t1")
        XCTAssertEqual(stored, original)
    }

    func testRecordsFilterByKindAndProject() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(upsertRecords: [
            record("t1", project: "p1", [Field.title: field("a", 1)]),
            record("t2", project: "p2", [Field.title: field("b", 1)]),
            record("p1", project: "p1", kind: .project, [Field.name: field("P", 1)]),
        ]))
        let inP1 = try await store.records(kind: .task, projectID: "p1")
        let allTasks = try await store.records(kind: .task, projectID: nil)
        let projects = try await store.records(kind: .project, projectID: nil)
        XCTAssertEqual(inP1.map(\.id), ["t1"])
        XCTAssertEqual(Set(allTasks.map(\.id)), ["t1", "t2"])
        XCTAssertEqual(projects.map(\.id), ["p1"])
    }

    // MARK: Outbox

    func testOutboxKeepsCreationOrderAndDequeueRemovesOnlyTheNamedMutations() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(enqueue: [mutation("m1"), mutation("m2")]))
        try await store.apply(StoreBatch(enqueue: [mutation("m3")]))
        var pending = try await store.pendingMutations()
        XCTAssertEqual(pending.map(\.id), ["m1", "m2", "m3"])

        try await store.apply(StoreBatch(dequeue: ["m2"]))
        pending = try await store.pendingMutations()
        XCTAssertEqual(pending.map(\.id), ["m1", "m3"])
        XCTAssertEqual(pending.first?.createdAt, Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testARecordAndItsMutationCommitInOneBatch() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(upsertRecords: [record("t1", [Field.title: field("x", 1)])], enqueue: [mutation("m1")]))
        let stored = try await store.record(id: "t1")
        let pending = try await store.pendingMutations()
        XCTAssertNotNil(stored)
        XCTAssertEqual(pending.count, 1, "an edit and its queued mutation are never separated")
    }

    // MARK: Cursor and clock

    func testCursorNeverMovesBackwards() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(cursor: 10))
        try await store.apply(StoreBatch(cursor: 4))
        let cursor = try await store.cursor()
        XCTAssertEqual(cursor, 10)
    }

    func testClockStateKeepsTheLargestStamp() async throws {
        let store = try makeStore()
        try await store.apply(StoreBatch(clockState: stamp(50)))
        try await store.apply(StoreBatch(clockState: stamp(20)))
        let clock = try await store.clockState()
        XCTAssertEqual(clock, stamp(50))
    }

    // MARK: Conflicts

    func testConflictsAreStoredListedDismissedAndNeverResurrected() async throws {
        let store = try makeStore()
        let c = conflict()
        try await store.apply(StoreBatch(conflicts: [c]))
        var listed = try await store.conflicts()
        XCTAssertEqual(listed, [c])

        try await store.apply(StoreBatch(dismissedConflicts: [c.id]))
        listed = try await store.conflicts()
        XCTAssertTrue(listed.isEmpty)

        try await store.apply(StoreBatch(conflicts: [c])) // the same remote write seen again on a later pull
        listed = try await store.conflicts()
        XCTAssertTrue(listed.isEmpty, "a dismissed notice must not come back")
    }

    // MARK: Change notifications

    func testChangesDescribeWhatWasWritten() async throws {
        let store = try makeStore()
        let stream = store.changes()
        try await store.apply(StoreBatch(upsertRecords: [record("t1", [Field.title: field("x", 1)])], enqueue: [mutation("m1")]))
        let change = await firstChange(stream) { _ in true }
        XCTAssertEqual(change?.projectIDs, ["p1"])
        XCTAssertEqual(change?.kinds, [.task])
        XCTAssertEqual(change?.outboxChanged, true)
        XCTAssertEqual(change?.conflictsChanged, false)
    }

    func testConflictChangesAreFlagged() async throws {
        let store = try makeStore()
        let stream = store.changes()
        try await store.apply(StoreBatch(conflicts: [conflict()]))
        let change = await firstChange(stream) { $0.conflictsChanged }
        XCTAssertEqual(change?.conflictsChanged, true)
        XCTAssertEqual(change?.outboxChanged, false)
    }

    private func firstChange(_ stream: AsyncStream<StoreChange>, where predicate: @escaping @Sendable (StoreChange) -> Bool) async -> StoreChange? {
        await withTaskGroup(of: StoreChange?.self) { group in
            group.addTask { for await change in stream where predicate(change) { return change }; return nil }
            group.addTask { try? await Task.sleep(for: .seconds(5)); return nil }
            let result = (await group.next()) ?? nil
            group.cancelAll()
            return result
        }
    }
}

final class InMemoryStoreContractTests: StoreContractTests {
    override func makeStore() throws -> LocalStore { InMemoryStore() }
}

final class SwiftDataStoreContractTests: StoreContractTests {
    override func makeStore() throws -> LocalStore { try PersistenceFactory.makeStore(inMemory: true) }

    func testTheSchemaIsVersionedAndMigrationReady() {
        XCTAssertEqual(SyncSchemaV1.versionIdentifier, Schema.Version(1, 0, 0))
        XCTAssertEqual(SyncMigrationPlan.schemas.count, 1)
        XCTAssertTrue(SyncMigrationPlan.stages.isEmpty)
    }

    /// The point of "local data persistence": quit the app, relaunch, everything is still there.
    func testEverythingSurvivesClosingAndReopeningTheDatabaseFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("syncspace-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("test.store")

        do {
            let first = try PersistenceFactory.makeStore(storeURL: url)
            try await first.apply(StoreBatch(
                upsertRecords: [record("t1", [Field.title: field("Persisted", 10, prev: stamp(1))])],
                enqueue: [mutation("m1"), mutation("m2")],
                cursor: 9,
                conflicts: [conflict()],
                clockState: stamp(77)
            ))
        }

        let second = try PersistenceFactory.makeStore(storeURL: url)
        let stored = try await second.record(id: "t1")
        let pending = try await second.pendingMutations()
        let cursor = try await second.cursor()
        let conflicts = try await second.conflicts()
        let clock = try await second.clockState()
        XCTAssertEqual(stored?[Field.title]?.stringValue, "Persisted")
        XCTAssertEqual(stored?.fields[Field.title]?.prev, stamp(1))
        XCTAssertEqual(pending.map(\.id), ["m1", "m2"], "unsent edits survive a relaunch, in order")
        XCTAssertEqual(cursor, 9)
        XCTAssertEqual(conflicts.count, 1)
        XCTAssertEqual(clock, stamp(77))
    }

    func testEachUserGetsTheirOwnDatabaseFile() throws {
        let alice = try PersistenceFactory.defaultStoreURL(userID: "alice")
        let bob = try PersistenceFactory.defaultStoreURL(userID: "bob")
        let hostile = try PersistenceFactory.defaultStoreURL(userID: "../../etc/passwd")
        XCTAssertNotEqual(alice, bob)
        XCTAssertEqual(hostile.deletingLastPathComponent(), alice.deletingLastPathComponent(), "an odd user id cannot escape the app's directory")
    }
}
