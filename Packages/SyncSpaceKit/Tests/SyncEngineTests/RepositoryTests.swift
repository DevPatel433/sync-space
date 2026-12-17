import SyncCore
import SyncTesting
import XCTest
@testable import SyncEngine

/// Repositories against a real engine and store. The device stays offline so every assertion is about
/// local behaviour (what the person sees and what is queued), never about the network.
final class RepositoryTests: XCTestCase {
    private var device: Device!
    private var projectID: String!

    override func setUp() async throws {
        device = Harness.device("A", server: Harness.server(), online: false)
        projectID = try await device.projects.createProject(name: "Board", colorHex: "#4F6BED").id
    }

    private func titles(_ status: TaskStatus) async throws -> [String] {
        let stream = device.tasks.observeTasks(projectID: projectID)
        let latest = await firstValue(of: stream) { _ in true }
        return (latest ?? []).filter { $0.status == status }.map(\.title)
    }

    // MARK: Ordering

    func testNewTasksAreAppendedToTheEndOfTheirColumn() async throws {
        for title in ["A", "B", "C"] { try await device.tasks.createTask(projectID: projectID, title: title, status: .todo) }
        try await device.tasks.createTask(projectID: projectID, title: "D", status: .doing)
        let todo = try await titles(.todo)
        let doing = try await titles(.doing)
        XCTAssertEqual(todo, ["A", "B", "C"])
        XCTAssertEqual(doing, ["D"])
    }

    func testMoveWithinAColumnPutsTheCardAtTheRequestedIndex() async throws {
        let a = try await device.tasks.createTask(projectID: projectID, title: "A", status: .todo)
        _ = try await device.tasks.createTask(projectID: projectID, title: "B", status: .todo)
        let c = try await device.tasks.createTask(projectID: projectID, title: "C", status: .todo)

        try await device.tasks.move(taskID: c.id, to: .todo, atIndex: 0)
        var order = try await titles(.todo)
        XCTAssertEqual(order, ["C", "A", "B"])

        try await device.tasks.move(taskID: a.id, to: .todo, atIndex: .max)
        order = try await titles(.todo)
        XCTAssertEqual(order, ["C", "B", "A"], "an index past the end clamps to the end")
    }

    func testMoveAcrossColumnsChangesStatusAndLandsAtTheIndex() async throws {
        let a = try await device.tasks.createTask(projectID: projectID, title: "A", status: .todo)
        _ = try await device.tasks.createTask(projectID: projectID, title: "B", status: .todo)
        _ = try await device.tasks.createTask(projectID: projectID, title: "D", status: .doing)

        try await device.tasks.move(taskID: a.id, to: .doing, atIndex: 0)

        let todo = try await titles(.todo)
        let doing = try await titles(.doing)
        XCTAssertEqual(todo, ["B"])
        XCTAssertEqual(doing, ["A", "D"])
    }

    func testMovingACardToWhereItAlreadyIsQueuesNothing() async throws {
        _ = try await device.tasks.createTask(projectID: projectID, title: "A", status: .todo)
        let b = try await device.tasks.createTask(projectID: projectID, title: "B", status: .todo)
        let before = await device.pendingCount()

        try await device.tasks.move(taskID: b.id, to: .todo, atIndex: 1)

        let after = await device.pendingCount()
        XCTAssertEqual(before, after)
    }

    func testReorderingWritesExactlyOneRecordsFieldsAndNoSiblings() async throws {
        for title in ["A", "B", "C", "D"] { try await device.tasks.createTask(projectID: projectID, title: title, status: .todo) }
        let pendingBefore = try await device.store.pendingMutations().count
        let tasks = try await device.store.records(kind: .task, projectID: projectID)
        let d = try XCTUnwrap(tasks.first { $0[Field.title]?.stringValue == "D" })

        try await device.tasks.move(taskID: d.id, to: .todo, atIndex: 0)

        let added = try await device.store.pendingMutations().dropFirst(pendingBefore)
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.recordID, d.id, "fractional indexing means a drag touches one record")
        let changedFields = Set(added.first.map { Array($0.fields.keys) } ?? [])
        XCTAssertEqual(changedFields, [Field.position], "same column, so only the position changes")
    }

    func testInsertingAmongTasksWithIdenticalPositionsDoesNotTrapAndStillOrders() async throws {
        // Two devices inserted at the same spot while offline: equal keys, ordered by id.
        for id in ["x", "y"] {
            try await device.engine.write(kind: .task, id: id, projectID: projectID, changes: [
                Field.title: .string(id.uppercased()), Field.status: .string("todo"), Field.position: .string("V"),
            ])
        }
        let c = try await device.tasks.createTask(projectID: projectID, title: "C", status: .todo)

        try await device.tasks.move(taskID: c.id, to: .todo, atIndex: 1)

        let order = try await titles(.todo)
        XCTAssertEqual(order.sorted(), ["C", "X", "Y"])
        XCTAssertEqual(Array(order.prefix(2)), ["X", "Y"])
    }

    // MARK: Delete / restore / update

    func testDeleteHidesTheTaskAndRestoreBringsItBack() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "Gone soon", status: .todo)
        try await device.tasks.delete(taskID: task.id)
        var visible = try await titles(.todo)
        XCTAssertEqual(visible, [])

        try await device.tasks.restore(taskID: task.id)
        visible = try await titles(.todo)
        XCTAssertEqual(visible, ["Gone soon"])
    }

    func testBlankTitlesAreRejectedAndUnknownTasksReportNotFound() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "Real", status: .todo)
        do { try await device.tasks.update(taskID: task.id, edit: TaskEdit(title: "   ")); XCTFail("expected invalidTitle") }
        catch { XCTAssertEqual(error as? RepositoryError, .invalidTitle) }
        do { try await device.tasks.createTask(projectID: projectID, title: " ", status: .todo); XCTFail("expected invalidTitle") }
        catch { XCTAssertEqual(error as? RepositoryError, .invalidTitle) }
        do { try await device.tasks.update(taskID: "nope", edit: TaskEdit(title: "x")); XCTFail("expected notFound") }
        catch { XCTAssertEqual(error as? RepositoryError, .notFound) }
    }

    func testSavingUnchangedValuesQueuesNothingSoAutosaveCanBeChatty() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "Same", status: .todo)
        let before = await device.pendingCount()

        try await device.tasks.update(taskID: task.id, edit: TaskEdit(title: "Same", notes: "", priority: .normal))
        try await device.tasks.update(taskID: task.id, edit: TaskEdit())

        let after = await device.pendingCount()
        XCTAssertEqual(before, after)
    }

    func testTitlesAreTrimmed() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "  Padded  ", status: .todo)
        XCTAssertEqual(task.title, "Padded")
    }

    func testAssigneeAndDueDateCanBeSetAndCleared() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "T", status: .todo)
        let due = Date(timeIntervalSince1970: 1_800_100_000)
        try await device.tasks.update(taskID: task.id, edit: TaskEdit(assigneeID: .some("bob"), dueDate: .some(due)))
        var current = await device.task(task.id)
        XCTAssertEqual(current?.assigneeID, "bob")
        XCTAssertEqual(current?.dueDate, due)

        try await device.tasks.update(taskID: task.id, edit: TaskEdit(assigneeID: .some(nil), dueDate: .some(nil)))
        current = await device.task(task.id)
        XCTAssertNil(current?.assigneeID, "a double optional distinguishes 'clear' from 'leave alone'")
        XCTAssertNil(current?.dueDate)

        try await device.tasks.update(taskID: task.id, edit: TaskEdit(notes: "only notes"))
        current = await device.task(task.id)
        XCTAssertEqual(current?.notes, "only notes")
    }

    func testResavingAnUnchangedDueDateAfterAServerRoundTripQueuesNothing() async throws {
        // The server hands back whole-number doubles as ints; that must not look like an edit.
        let task = try await device.tasks.createTask(projectID: projectID, title: "T", status: .todo)
        let due = Date(timeIntervalSince1970: 1_800_100_000)
        try await device.tasks.update(taskID: task.id, edit: TaskEdit(dueDate: .some(due)))
        let roundTripped = EntityRecord(id: task.id, kind: .task, projectID: projectID, fields: [
            Field.dueDate: Stamped(value: .int(1_800_100_000), stamp: HLC(wall: 4_000_000_000_000, counter: 0, node: "srv")),
        ])
        try await device.store.apply(StoreBatch(upsertRecords: [roundTripped]))
        let before = await device.pendingCount()

        try await device.tasks.update(taskID: task.id, edit: TaskEdit(dueDate: .some(due)))

        let after = await device.pendingCount()
        XCTAssertEqual(before, after)
    }

    // MARK: Observation

    func testObserveTasksEmitsCurrentStateFirstThenEveryChange() async throws {
        // A stream cannot be reused once its consumer stops iterating, so each question gets its own.
        let initial = await firstValue(of: device.tasks.observeTasks(projectID: projectID)) { _ in true }
        XCTAssertEqual(initial?.count, 0)

        async let observed = firstValue(of: device.tasks.observeTasks(projectID: projectID)) { $0.count == 1 }
        try await device.tasks.createTask(projectID: projectID, title: "Appears", status: .todo)
        let updated = await observed
        XCTAssertEqual(updated?.first?.title, "Appears")
        XCTAssertEqual(updated?.first?.hasPendingChanges, true, "offline, so it is waiting to sync")
    }

    func testObserveTaskReportsNilForUnknownAndTheTaskOnceItExists() async throws {
        let task = try await device.tasks.createTask(projectID: projectID, title: "Here", status: .todo)
        let found = await firstValue(of: device.tasks.observeTask(id: task.id)) { $0 != nil }
        XCTAssertEqual(found??.title, "Here")
        let missing = await firstValue(of: device.tasks.observeTask(id: "nope")) { _ in true }
        XCTAssertNotNil(missing, "emits a value")
        XCTAssertNil(missing ?? nil, "and the value is nil")
    }

    // MARK: Projects

    func testProjectsAreSortedByNameAndArchiveAndRenameWork() async throws {
        let z = try await device.projects.createProject(name: "Zebra", colorHex: "#EF4444")
        _ = try await device.projects.createProject(name: "apple", colorHex: "#10B981")

        var list = await firstValue(of: device.projects.observeProjects()) { $0.count == 3 }
        XCTAssertEqual(list?.map(\.name), ["apple", "Board", "Zebra"], "case-insensitive alphabetical")

        try await device.projects.rename(projectID: z.id, to: "  Aardvark ")
        try await device.projects.setArchived(projectID: z.id, archived: true)
        list = await firstValue(of: device.projects.observeProjects()) { $0.contains { $0.name == "Aardvark" && $0.isArchived } }
        XCTAssertNotNil(list)
    }

    func testBlankProjectNamesAreRejected() async {
        do { _ = try await device.projects.createProject(name: "  ", colorHex: "#fff"); XCTFail("expected invalidTitle") }
        catch { XCTAssertEqual(error as? RepositoryError, .invalidTitle) }
    }
}
