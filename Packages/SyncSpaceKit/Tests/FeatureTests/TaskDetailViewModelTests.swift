import SyncCore
import XCTest
@testable import FeatureTask

@MainActor
final class TaskDetailViewModelTests: XCTestCase {
    private struct Rig {
        let vm: TaskDetailViewModel
        let tasks: FakeTaskRepository
        let conflicts: FakeConflictRepository
        let coordinator: SpyTaskDetailCoordinator
    }

    private var observation: Task<Void, Never>?

    override func tearDown() async throws { observation?.cancel() }

    private func original(title: String = "Original", notes: String = "n") -> TaskItem {
        makeTask("t1", title, position: "V", notes: notes)
    }

    private func start(items: [TaskItem]? = nil) async -> Rig {
        let tasks = FakeTaskRepository(), conflicts = FakeConflictRepository(), coordinator = SpyTaskDetailCoordinator()
        let vm = TaskDetailViewModel(taskID: "t1", tasks: tasks, conflicts: conflicts, directory: FakeMemberDirectory(),
                                     coordinator: coordinator, autosaveDebounce: .milliseconds(20))
        tasks.publish(items ?? [original()])
        observation = Task { await vm.observe() }
        return Rig(vm: vm, tasks: tasks, conflicts: conflicts, coordinator: coordinator)
    }

    private func settle(_ rig: Rig) async {
        let loaded = await waitFor { rig.vm.title == "Original" }
        XCTAssertTrue(loaded)
    }

    // MARK: Loading

    func testStoredValuesAppearInTheForm() async {
        let rig = await start(items: [makeTask("t1", "Write docs", .doing, position: "V", assignee: "bob", notes: "Details")])
        let ok = await waitFor { rig.vm.title == "Write docs" }
        XCTAssertTrue(ok)
        XCTAssertEqual(rig.vm.notes, "Details")
        XCTAssertEqual(rig.vm.status, .doing)
        XCTAssertEqual(rig.vm.assigneeID, "bob")
        let members = await waitFor { rig.vm.members.count == 2 }
        XCTAssertTrue(members)
    }

    func testATaskThatDisappearsIsReportedAsMissing() async {
        let rig = await start(items: [])
        let ok = await waitFor { rig.vm.isMissing }
        XCTAssertTrue(ok, "e.g. a teammate deleted it while the screen was open")
    }

    // MARK: Autosave

    func testTypingIsDebouncedIntoASingleWrite() async throws {
        let rig = await start()
        await settle(rig)

        rig.vm.title = "N"
        rig.vm.title = "Ne"
        rig.vm.title = "New"
        let saved = await waitFor { !rig.tasks.updates.isEmpty }
        XCTAssertTrue(saved)
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(rig.tasks.updates, [.init(taskID: "t1", edit: TaskEdit(title: "New"))], "one write for the burst, carrying only what changed")
    }

    func testFlushSavesPendingTextImmediatelyWithoutWaitingForTheDebounce() async {
        let rig = await start()
        await settle(rig)
        rig.vm.notes = "Written just before closing"

        await rig.vm.flush()

        XCTAssertEqual(rig.tasks.updates.first, .init(taskID: "t1", edit: TaskEdit(notes: "Written just before closing")))
    }

    func testABlankTitleIsNeverSaved() async throws {
        let rig = await start()
        await settle(rig)
        rig.vm.title = "   "
        try await Task.sleep(for: .milliseconds(120))
        await rig.vm.flush()
        XCTAssertFalse(rig.vm.canSaveTitle)
        XCTAssertTrue(rig.tasks.updates.isEmpty)
    }

    // MARK: Live updates while editing

    func testARemoteChangeToAnUntouchedFieldIsAdoptedLive() async {
        let rig = await start()
        await settle(rig)
        rig.tasks.publish([original(title: "Renamed by a teammate")])
        let ok = await waitFor { rig.vm.title == "Renamed by a teammate" }
        XCTAssertTrue(ok)
    }

    func testARemoteChangeNeverOverwritesWhatIsBeingTyped() async {
        let rig = await start()
        await settle(rig)

        rig.vm.title = "My draft" // the person is mid-edit
        rig.tasks.publish([original(title: "Remote title", notes: "remote notes")])
        let adoptedNotes = await waitFor { rig.vm.notes == "remote notes" } // untouched field follows the remote
        XCTAssertTrue(adoptedNotes)
        XCTAssertEqual(rig.vm.title, "My draft", "the draft is kept; saving it makes it the newest edit")
    }

    // MARK: Discrete fields

    func testPickerChangesSaveAtOnceAndClearingUsesTheDoubleOptional() async {
        let rig = await start()
        await settle(rig)
        let due = Date(timeIntervalSince1970: 1_800_100_000)

        await rig.vm.setAssignee("bob")
        await rig.vm.setAssignee(nil)
        await rig.vm.setPriority(.high)
        await rig.vm.setDueDate(due)
        await rig.vm.setDueDate(nil)

        XCTAssertEqual(rig.tasks.updates.map(\.edit), [
            TaskEdit(assigneeID: .some("bob")),
            TaskEdit(assigneeID: .some(nil)),
            TaskEdit(priority: .high),
            TaskEdit(dueDate: .some(due)),
            TaskEdit(dueDate: .some(nil)),
        ])
        XCTAssertEqual(rig.vm.priority, .high)
    }

    func testChangingStatusMovesTheCardToTheEndOfTheNewColumn() async {
        let rig = await start()
        await settle(rig)
        await rig.vm.setStatus(.todo) // unchanged: nothing to do
        await rig.vm.setStatus(.done)
        XCTAssertEqual(rig.tasks.moves, [.init(taskID: "t1", status: .done, index: .max)])
    }

    // MARK: Delete, conflicts, errors

    func testDeleteRemovesTheTaskAndClosesTheScreen() async {
        let rig = await start()
        await settle(rig)
        await rig.vm.delete()
        XCTAssertEqual(rig.tasks.deleted, ["t1"])
        XCTAssertEqual(rig.coordinator.finishCount, 1)
    }

    func testOnlyConflictsAboutThisTaskAreCountedAndReviewIsRoutedThroughTheCoordinator() async {
        let rig = await start()
        await settle(rig)
        func conflict(_ id: String, record: String) -> ConflictRecord {
            ConflictRecord(id: id, recordID: record, projectID: "p1", field: Field.title, localValue: .string("a"), remoteValue: .string("b"),
                           remoteStamp: HLC(wall: 1, counter: 0, node: "x"), detectedAt: Date())
        }
        rig.conflicts.publish([conflict("c1", record: "t1"), conflict("c2", record: "someone-else")])
        let ok = await waitFor { rig.vm.conflictCount == 1 }
        XCTAssertTrue(ok)

        rig.vm.reviewConflicts()
        XCTAssertEqual(rig.coordinator.conflictRequests, ["t1"])
    }

    func testAFailedSaveIsSurfacedToThePerson() async {
        let rig = await start()
        await settle(rig)
        rig.tasks.failEverything()
        await rig.vm.setPriority(.high)
        XCTAssertNotNil(rig.vm.errorMessage)
    }
}
