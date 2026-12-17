import SyncCore
import XCTest
@testable import FeatureBoard

@MainActor
final class BoardViewModelTests: XCTestCase {
    private struct Rig {
        let vm: BoardViewModel
        let tasks: FakeTaskRepository
        let projects: FakeProjectRepository
        let coordinator: SpyBoardCoordinator
    }

    private var observation: Task<Void, Never>?

    override func tearDown() async throws { observation?.cancel() }

    private func makeRig(undoWindow: Duration = .seconds(6)) -> Rig {
        let tasks = FakeTaskRepository(), projects = FakeProjectRepository(), coordinator = SpyBoardCoordinator()
        let vm = BoardViewModel(projectID: "p1", currentUserID: "alice", tasks: tasks, projects: projects, directory: FakeMemberDirectory(),
                                coordinator: coordinator, searchDebounce: .milliseconds(10), undoWindow: undoWindow)
        return Rig(vm: vm, tasks: tasks, projects: projects, coordinator: coordinator)
    }

    /// A small board: todo [A, B, C], doing [D].
    private var sample: [TaskItem] {
        [makeTask("A", "Alpha", position: "a"), makeTask("B", "Beta", position: "b"), makeTask("C", "Gamma", position: "c"),
         makeTask("D", "Delta", .doing, position: "a")]
    }

    private func start(_ rig: Rig, with items: [TaskItem]) async {
        rig.tasks.publish(items)
        observation = Task { await rig.vm.observe() }
        let loaded = await waitFor { rig.vm.isLoaded && rig.vm.columns.flatMap(\.tasks).count == items.count }
        XCTAssertTrue(loaded, "the board should populate from the repository")
    }

    // MARK: Pure grouping and filtering

    func testColumnsAreGroupedByStatusSortedByPositionAndFiltered() {
        let tasks = [
            makeTask("a", "Alpha", position: "b"), makeTask("b", "Beta", position: "a"),
            makeTask("c", "Gamma", .doing, position: "a", assignee: "alice", notes: "deploy plan"),
            makeTask("d", "Delta", .done, position: "a", assignee: "bob"),
        ]
        let all = BoardViewModel.makeColumns(tasks: tasks, query: "", onlyMineUserID: nil)
        XCTAssertEqual(all.map(\.status), [.todo, .doing, .done])
        XCTAssertEqual(all[0].tasks.map(\.id), ["b", "a"], "ordered by position key")

        XCTAssertEqual(BoardViewModel.makeColumns(tasks: tasks, query: "ALPHA", onlyMineUserID: nil).flatMap(\.tasks).map(\.id), ["a"], "case-insensitive title match")
        XCTAssertEqual(BoardViewModel.makeColumns(tasks: tasks, query: "deploy", onlyMineUserID: nil).flatMap(\.tasks).map(\.id), ["c"], "notes are searched too")
        XCTAssertEqual(BoardViewModel.makeColumns(tasks: tasks, query: "", onlyMineUserID: "alice").flatMap(\.tasks).map(\.id), ["c"])
        XCTAssertEqual(BoardViewModel.makeColumns(tasks: tasks, query: "zzz", onlyMineUserID: nil).flatMap(\.tasks), [])
    }

    func testEmptyColumnsAreStillPresentSoTheyRemainDropTargets() {
        XCTAssertEqual(BoardViewModel.makeColumns(tasks: [], query: "", onlyMineUserID: nil).map(\.status), TaskStatus.allCases)
    }

    // MARK: Observation

    func testBoardShowsTheProjectHeaderMembersAndTasks() async {
        let rig = makeRig()
        rig.projects.publish([Project(id: "p1", name: "Roadmap", colorHex: "#14B8A6")])
        await start(rig, with: sample)
        let ready = await waitFor { rig.vm.projectName == "Roadmap" && rig.vm.memberNames["alice"] == "Alice Adams" }
        XCTAssertTrue(ready)
        XCTAssertEqual(rig.vm.projectColorHex, "#14B8A6")
        XCTAssertEqual(rig.vm.columns[0].tasks.map(\.id), ["A", "B", "C"])
        XCTAssertEqual(rig.vm.columns[1].tasks.map(\.id), ["D"])
    }

    func testSearchAndMyTasksFiltersUpdateTheColumns() async {
        let rig = makeRig()
        await start(rig, with: [makeTask("A", "Alpha", position: "a", assignee: "alice"), makeTask("B", "Beta", position: "b")])

        rig.vm.searchText = "beta"
        var ok = await waitFor { rig.vm.columns.flatMap(\.tasks).map(\.id) == ["B"] }
        XCTAssertTrue(ok)

        rig.vm.searchText = ""
        rig.vm.showOnlyMine = true
        ok = await waitFor { rig.vm.columns.flatMap(\.tasks).map(\.id) == ["A"] }
        XCTAssertTrue(ok)
    }

    // MARK: Drag and drop

    func testDropComputesTheIndexAmongTheOtherCardsOfTheTargetColumn() async {
        let rig = makeRig()
        await start(rig, with: sample)

        await rig.vm.drop(taskID: "A", to: .todo, before: "C")      // others [B, C] → before C is index 1
        await rig.vm.drop(taskID: "A", to: .todo, before: nil)      // append → index 2
        await rig.vm.drop(taskID: "C", to: .todo, before: "A")      // others [A, B] → index 0
        await rig.vm.drop(taskID: "B", to: .todo, before: "B")      // dropped on itself: nothing
        await rig.vm.drop(taskID: "A", to: .doing, before: "D")     // other column, before D → 0
        await rig.vm.drop(taskID: "A", to: .doing, before: nil)     // other column, append → 1
        await rig.vm.drop(taskID: "A", to: .todo, before: "gone")   // target vanished (deleted remotely) → append

        XCTAssertEqual(rig.tasks.moves, [
            .init(taskID: "A", status: .todo, index: 1),
            .init(taskID: "A", status: .todo, index: 2),
            .init(taskID: "C", status: .todo, index: 0),
            .init(taskID: "A", status: .doing, index: 0),
            .init(taskID: "A", status: .doing, index: 1),
            .init(taskID: "A", status: .todo, index: 2),
        ])
    }

    func testDropIsResolvedAgainstTheFullColumnEvenWhileASearchHidesCards() async {
        let rig = makeRig()
        await start(rig, with: sample)
        rig.vm.searchText = "gamma" // only C is visible
        let filtered = await waitFor { rig.vm.columns[0].tasks.map(\.id) == ["C"] }
        XCTAssertTrue(filtered)

        await rig.vm.drop(taskID: "A", to: .todo, before: "C")

        XCTAssertEqual(rig.tasks.moves, [.init(taskID: "A", status: .todo, index: 1)], "index 1 among the real [B, C], not 0 among the visible [C]")
    }

    func testMoveToEndUsedByTheContextMenuAndAccessibilityActions() async {
        let rig = makeRig()
        await start(rig, with: sample)
        await rig.vm.moveToEnd(of: .done, taskID: "A")
        XCTAssertEqual(rig.tasks.moves, [.init(taskID: "A", status: .done, index: .max)])
    }

    func testAFailedMoveIsReportedAndCanBeDismissed() async {
        let rig = makeRig()
        await start(rig, with: sample)
        rig.tasks.failEverything()
        await rig.vm.drop(taskID: "A", to: .todo, before: nil)
        XCTAssertNotNil(rig.vm.errorMessage)
        rig.vm.dismissError()
        XCTAssertNil(rig.vm.errorMessage)
    }

    // MARK: Quick add

    func testQuickAddTrimsCreatesAndStaysOpenForTheNextTask() async {
        let rig = makeRig()
        rig.vm.beginComposing(in: .doing)
        rig.vm.draftTitle = "  New card  "
        await rig.vm.commitComposing()

        XCTAssertEqual(rig.tasks.created, [.init(title: "New card", status: .doing)])
        XCTAssertEqual(rig.vm.draftTitle, "")
        XCTAssertEqual(rig.vm.composingStatus, .doing, "ready for the next one")

        await rig.vm.commitComposing() // empty input closes the composer
        XCTAssertNil(rig.vm.composingStatus)
        XCTAssertEqual(rig.tasks.created.count, 1)
    }

    // MARK: Delete with undo

    func testDeleteOffersUndoWhichRestoresTheTask() async {
        let rig = makeRig()
        await start(rig, with: sample)
        let alpha = sample[0]

        await rig.vm.delete(alpha)
        XCTAssertEqual(rig.tasks.deleted, ["A"])
        XCTAssertEqual(rig.vm.recentlyDeleted?.id, "A")

        await rig.vm.undoDelete()
        XCTAssertEqual(rig.tasks.restored, ["A"])
        XCTAssertNil(rig.vm.recentlyDeleted)
    }

    func testTheUndoOfferExpires() async {
        let rig = makeRig(undoWindow: .milliseconds(40))
        await start(rig, with: sample)
        await rig.vm.delete(sample[0])
        XCTAssertNotNil(rig.vm.recentlyDeleted)
        let expired = await waitFor { rig.vm.recentlyDeleted == nil }
        XCTAssertTrue(expired)
        XCTAssertTrue(rig.tasks.restored.isEmpty)
    }

    func testSelectingACardTellsTheCoordinator() async {
        let rig = makeRig()
        rig.vm.select(sample[2])
        XCTAssertEqual(rig.coordinator.selected, ["C"])
    }
}
