import Combine
import SyncCore
import XCTest
@testable import FeatureProjects
@testable import FeatureSync

@MainActor
final class ProjectsViewModelTests: XCTestCase {
    private var observation: Task<Void, Never>?

    override func tearDown() async throws { observation?.cancel() }

    private let projects = [
        Project(id: "1", name: "Roadmap"), Project(id: "2", name: "Website"),
        Project(id: "3", name: "Old campaign", isArchived: true),
    ]

    func testFilteringByTextAndArchivedState() {
        XCTAssertEqual(ProjectsViewModel.filter(projects, query: "", showArchived: false).map(\.id), ["1", "2"])
        XCTAssertEqual(ProjectsViewModel.filter(projects, query: "", showArchived: true).map(\.id), ["1", "2", "3"])
        XCTAssertEqual(ProjectsViewModel.filter(projects, query: "  ROAD ", showArchived: false).map(\.id), ["1"])
        XCTAssertEqual(ProjectsViewModel.filter(projects, query: "campaign", showArchived: false), [], "archived stays hidden even if it matches")
    }

    func testObservedProjectsRespectSearchAndTheArchivedToggle() async {
        let repo = FakeProjectRepository(), coordinator = SpyProjectsCoordinator()
        let vm = ProjectsViewModel(repository: repo, coordinator: coordinator, searchDebounce: .milliseconds(10))
        repo.publish(projects)
        observation = Task { await vm.observe() }

        var ok = await waitFor { vm.isLoaded && vm.visibleProjects.map(\.id) == ["1", "2"] }
        XCTAssertTrue(ok)

        vm.showArchived = true
        ok = await waitFor { vm.visibleProjects.count == 3 }
        XCTAssertTrue(ok)

        vm.searchText = "web"
        ok = await waitFor { vm.visibleProjects.map(\.id) == ["2"] }
        XCTAssertTrue(ok)
    }

    func testCreatingAProjectClosesTheSheetAndOpensItsBoard() async {
        let repo = FakeProjectRepository(), coordinator = SpyProjectsCoordinator()
        let vm = ProjectsViewModel(repository: repo, coordinator: coordinator)
        vm.isPresentingNewProject = true
        vm.newProjectName = "Launch"
        XCTAssertTrue(vm.canCreateProject)

        await vm.createProject()

        XCTAssertEqual(repo.created, ["Launch"])
        XCTAssertFalse(vm.isPresentingNewProject)
        XCTAssertEqual(vm.newProjectName, "")
        XCTAssertEqual(coordinator.selected, ["new-project"])
    }

    func testBlankNamesCannotBeSubmitted() async {
        let repo = FakeProjectRepository(), coordinator = SpyProjectsCoordinator()
        let vm = ProjectsViewModel(repository: repo, coordinator: coordinator)
        vm.newProjectName = "   "
        XCTAssertFalse(vm.canCreateProject)
        await vm.createProject()
        XCTAssertTrue(repo.created.isEmpty)
        XCTAssertTrue(coordinator.selected.isEmpty)
    }

    func testFailuresAreReportedAndTheSheetStaysOpenSoNothingIsLost() async {
        let repo = FakeProjectRepository(), coordinator = SpyProjectsCoordinator()
        repo.failEverything()
        let vm = ProjectsViewModel(repository: repo, coordinator: coordinator)
        vm.isPresentingNewProject = true
        vm.newProjectName = "Launch"
        await vm.createProject()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.isPresentingNewProject)
        XCTAssertEqual(vm.newProjectName, "Launch")
    }

    func testArchivingGoesThroughTheRepository() async {
        let repo = FakeProjectRepository()
        let vm = ProjectsViewModel(repository: repo, coordinator: SpyProjectsCoordinator())
        await vm.setArchived(projects[0], archived: true)
        XCTAssertEqual(repo.archived, ["1": true])
    }
}

final class SyncStatusPresentationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testFullySyncedIsSilent() {
        let p = SyncStatusPresentation.make(from: SyncStatus(state: .idle, pendingChanges: 0), now: now)
        XCTAssertFalse(p.isVisible, "calm UI: nothing to say when everything is saved")
        XCTAssertEqual(p.text, "All changes synced")
    }

    func testPendingChangesArePluralisedCorrectly() {
        XCTAssertEqual(SyncStatusPresentation.make(from: SyncStatus(state: .idle, pendingChanges: 1), now: now).text, "1 change waiting to sync")
        XCTAssertEqual(SyncStatusPresentation.make(from: SyncStatus(state: .idle, pendingChanges: 3), now: now).text, "3 changes waiting to sync")
        XCTAssertTrue(SyncStatusPresentation.make(from: SyncStatus(state: .idle, pendingChanges: 3), now: now).isVisible)
    }

    func testSyncingMentionsHowMuchIsBeingSent() {
        XCTAssertEqual(SyncStatusPresentation.make(from: SyncStatus(state: .syncing, pendingChanges: 0), now: now).text, "Syncing…")
        XCTAssertEqual(SyncStatusPresentation.make(from: SyncStatus(state: .syncing, pendingChanges: 2), now: now).text, "Syncing 2 changes…")
        XCTAssertEqual(SyncStatusPresentation.make(from: SyncStatus(state: .syncing), now: now).tone, .progress)
    }

    func testOfflineReassuresThatWorkIsSafe() {
        let empty = SyncStatusPresentation.make(from: SyncStatus(state: .offline, pendingChanges: 0), now: now)
        XCTAssertEqual(empty.text, "Offline · changes are saved on this device")
        let queued = SyncStatusPresentation.make(from: SyncStatus(state: .offline, pendingChanges: 1), now: now)
        XCTAssertEqual(queued.text, "Offline · 1 change will sync when you're back online")
        XCTAssertEqual(queued.tone, .warning)
        XCTAssertTrue(queued.isVisible)
    }

    func testRetryingCountsDownRoundedUp() {
        let status = SyncStatus(state: .retrying(attempt: 2, nextAttemptAt: now.addingTimeInterval(5.2)), pendingChanges: 1)
        XCTAssertEqual(SyncStatusPresentation.make(from: status, now: now).text, "Sync paused (attempt 2). Retrying in 6s")
        let overdue = SyncStatus(state: .retrying(attempt: 1, nextAttemptAt: now.addingTimeInterval(-3)), pendingChanges: 1)
        XCTAssertTrue(SyncStatusPresentation.make(from: overdue, now: now).text.hasSuffix("in 0s"), "never a negative countdown")
    }

    func testFailureShowsTheMessageAsAnError() {
        let p = SyncStatusPresentation.make(from: SyncStatus(state: .failed(message: "Your session expired."), pendingChanges: 4), now: now)
        XCTAssertEqual(p.text, "Your session expired.")
        XCTAssertEqual(p.tone, .error)
    }
}

@MainActor
final class SyncStatusViewModelTests: XCTestCase {
    func testAShortSyncNeverFlashesABanner() async throws {
        let sync = FakeSync()
        let vm = SyncStatusViewModel(sync: sync, conflicts: FakeConflictRepository(), syncingFlashSuppression: .milliseconds(150))
        var seen: [String] = []
        let subscription = vm.$presentation.sink { seen.append($0.text) }
        defer { subscription.cancel() }

        sync.subject.send(SyncStatus(state: .syncing, pendingChanges: 0))
        sync.subject.send(SyncStatus(state: .idle, pendingChanges: 0, lastSyncedAt: Date()))
        try await Task.sleep(for: .milliseconds(400))

        XCTAssertFalse(seen.contains { $0.hasPrefix("Syncing") }, "a sub-second sync should be invisible, got \(seen)")
    }

    func testALongSyncDoesShowProgress() async {
        let sync = FakeSync()
        let vm = SyncStatusViewModel(sync: sync, conflicts: FakeConflictRepository(), syncingFlashSuppression: .milliseconds(30))
        sync.subject.send(SyncStatus(state: .syncing, pendingChanges: 2))
        let shown = await waitFor { vm.presentation.text == "Syncing 2 changes…" }
        XCTAssertTrue(shown)
    }

    func testOfflineIsShownImmediatelyAndRetryTriggersASync() async {
        let sync = FakeSync()
        let vm = SyncStatusViewModel(sync: sync, conflicts: FakeConflictRepository(), syncingFlashSuppression: .seconds(10))
        sync.subject.send(SyncStatus(state: .offline, pendingChanges: 2))
        let shown = await waitFor { vm.presentation.isVisible && vm.presentation.tone == .warning }
        XCTAssertTrue(shown, "only the transient `syncing` state is delayed")

        await vm.retry()
        XCTAssertEqual(sync.syncNowCalls, 1)
    }

    func testConflictBadgeCountFollowsTheRepository() async {
        let conflicts = FakeConflictRepository()
        let vm = SyncStatusViewModel(sync: FakeSync(), conflicts: conflicts)
        let task = Task { await vm.observeConflicts() }
        defer { task.cancel() }
        conflicts.publish([ConflictRecord(id: "c", recordID: "t", projectID: "p", field: Field.title, localValue: .string("a"), remoteValue: .string("b"),
                                          remoteStamp: HLC(wall: 1, counter: 0, node: "x"), detectedAt: Date())])
        let ok = await waitFor { vm.conflictCount == 1 }
        XCTAssertTrue(ok)
    }
}

@MainActor
final class ConflictsViewModelTests: XCTestCase {
    private var observation: Task<Void, Never>?

    override func tearDown() async throws { observation?.cancel() }

    private func conflict(_ id: String, record: String = "t1", field: String = Field.title, mine: FieldValue, theirs: FieldValue, title: String? = "Task") -> ConflictRecord {
        ConflictRecord(id: id, recordID: record, projectID: "p1", field: field, localValue: mine, remoteValue: theirs,
                       remoteStamp: HLC(wall: 2, counter: 0, node: "x"), detectedAt: Date(), recordTitle: title)
    }

    func testRowsDescribeTheConflictInPlainLanguageWithResolvedNames() {
        let names = ["alice": "Alice Adams", "bob": "Bob Brown"]
        let assignee = ConflictsViewModel.row(for: conflict("c1", field: Field.assignee, mine: .string("alice"), theirs: .string("bob")), names: names)
        XCTAssertEqual(assignee.heading, "Task")
        XCTAssertEqual(assignee.fieldLabel, "assignee")
        XCTAssertEqual(assignee.mine, "Alice Adams")
        XCTAssertEqual(assignee.theirs, "Bob Brown")

        let status = ConflictsViewModel.row(for: conflict("c2", field: Field.status, mine: .string("doing"), theirs: .string("done")), names: [:])
        XCTAssertEqual(status.mine, "In Progress")
        XCTAssertEqual(status.theirs, "Done")

        let priority = ConflictsViewModel.row(for: conflict("c3", field: Field.priority, mine: .int(0), theirs: .int(2)), names: [:])
        XCTAssertEqual(priority.mine, "Low")
        XCTAssertEqual(priority.theirs, "High")

        let cleared = ConflictsViewModel.row(for: conflict("c4", field: Field.assignee, mine: .string("bob"), theirs: .null), names: names)
        XCTAssertEqual(cleared.theirs, "none")

        let untitled = ConflictsViewModel.row(for: conflict("c5", mine: .string("a"), theirs: .string(""), title: nil), names: [:])
        XCTAssertEqual(untitled.heading, "Item")
        XCTAssertEqual(untitled.theirs, "empty")
    }

    func testFormattingOfEveryScalar() {
        XCTAssertEqual(ConflictFormatting.display(.bool(true), field: Field.archived), "yes")
        XCTAssertEqual(ConflictFormatting.display(.bool(false), field: Field.archived), "no")
        XCTAssertEqual(ConflictFormatting.fieldLabel(Field.dueDate), "due date")
        XCTAssertFalse(ConflictFormatting.display(.double(1_800_000_000), field: Field.dueDate).isEmpty)
    }

    func testOnlyConflictsForTheRequestedRecordAreListedAndActionsGoToTheRepository() async {
        let repo = FakeConflictRepository(), coordinator = SpyConflictsCoordinator()
        let vm = ConflictsViewModel(projectID: nil, recordID: "t1", repository: repo, directory: FakeMemberDirectory(), coordinator: coordinator)
        repo.publish([conflict("c1", mine: .string("a"), theirs: .string("b")), conflict("c2", record: "other", mine: .string("x"), theirs: .string("y"))])
        observation = Task { await vm.observe() }
        let ok = await waitFor { vm.rows.map(\.id) == ["c1"] }
        XCTAssertTrue(ok)

        let row = vm.rows[0]
        await vm.restoreMine(row)
        await vm.keepTheirs(row)
        vm.done()

        XCTAssertEqual(repo.restored, ["c1"])
        XCTAssertEqual(repo.dismissed, ["c1"])
        XCTAssertEqual(coordinator.finishCount, 1)
    }

    func testKeepAllTheirsDismissesEveryRow() async {
        let repo = FakeConflictRepository()
        let vm = ConflictsViewModel(projectID: nil, repository: repo, directory: FakeMemberDirectory(), coordinator: SpyConflictsCoordinator())
        repo.publish([conflict("c1", mine: .string("a"), theirs: .string("b")), conflict("c2", record: "t2", mine: .string("x"), theirs: .string("y"))])
        observation = Task { await vm.observe() }
        let loaded = await waitFor { vm.rows.count == 2 }
        XCTAssertTrue(loaded)

        await vm.keepAllTheirs()

        XCTAssertEqual(Set(repo.dismissed), ["c1", "c2"])
    }
}
