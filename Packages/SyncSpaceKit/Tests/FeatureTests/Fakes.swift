import Combine
import FeatureBoard
import FeatureProjects
import FeatureSync
import FeatureTask
import Foundation
import SyncCore
import XCTest

enum FakeError: Error { case failed }

/// Tiny lock helper shared by the fakes (they are called from the main actor and from stream tasks).
private final class Guarded<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read<R>(_ body: (Value) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(value) }
    func write(_ body: (inout Value) -> Void) { lock.lock(); body(&value); lock.unlock() }
}

final class FakeTaskRepository: TaskRepository, @unchecked Sendable {
    struct Move: Equatable { let taskID: String; let status: TaskStatus; let index: Int }
    struct Update: Equatable { let taskID: String; let edit: TaskEdit }
    struct Created: Equatable { let title: String; let status: TaskStatus }

    private let hub = Multicast<[TaskItem]>()
    private let tasks = Guarded<[TaskItem]>([])
    private let log = Guarded<(moves: [Move], updates: [Update], created: [Created], deleted: [String], restored: [String], shouldFail: Bool)>(([], [], [], [], [], false))

    var moves: [Move] { log.read { $0.moves } }
    var updates: [Update] { log.read { $0.updates } }
    var created: [Created] { log.read { $0.created } }
    var deleted: [String] { log.read { $0.deleted } }
    var restored: [String] { log.read { $0.restored } }
    func failEverything(_ fail: Bool = true) { log.write { $0.shouldFail = fail } }

    func publish(_ items: [TaskItem]) {
        tasks.write { $0 = items }
        hub.send(items)
    }

    private func check() throws { if log.read({ $0.shouldFail }) { throw FakeError.failed } }

    func observeTasks(projectID: String) -> AsyncStream<[TaskItem]> { hub.stream(initial: tasks.read { $0 }) }

    func observeTask(id: String) -> AsyncStream<TaskItem?> {
        let source = hub.stream(initial: tasks.read { $0 })
        return AsyncStream<TaskItem?> { continuation in
            let task = Task {
                for await items in source { continuation.yield(items.first { $0.id == id }) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    @discardableResult
    func createTask(projectID: String, title: String, status: TaskStatus) async throws -> TaskItem {
        try check()
        log.write { $0.created.append(Created(title: title, status: status)) }
        return TaskItem(id: "new-\(title)", projectID: projectID, title: title, status: status, position: "V")
    }

    func update(taskID: String, edit: TaskEdit) async throws {
        try check()
        log.write { $0.updates.append(Update(taskID: taskID, edit: edit)) }
    }

    func move(taskID: String, to status: TaskStatus, atIndex index: Int) async throws {
        try check()
        log.write { $0.moves.append(Move(taskID: taskID, status: status, index: index)) }
    }

    func delete(taskID: String) async throws { try check(); log.write { $0.deleted.append(taskID) } }
    func restore(taskID: String) async throws { try check(); log.write { $0.restored.append(taskID) } }
}

final class FakeProjectRepository: ProjectRepository, @unchecked Sendable {
    private let hub = Multicast<[Project]>()
    private let projects = Guarded<[Project]>([])
    private let log = Guarded<(created: [String], archived: [String: Bool], shouldFail: Bool)>(([], [:], false))

    var created: [String] { log.read { $0.created } }
    var archived: [String: Bool] { log.read { $0.archived } }
    func failEverything() { log.write { $0.shouldFail = true } }

    func publish(_ items: [Project]) { projects.write { $0 = items }; hub.send(items) }

    func observeProjects() -> AsyncStream<[Project]> { hub.stream(initial: projects.read { $0 }) }

    @discardableResult
    func createProject(name: String, colorHex: String) async throws -> Project {
        if log.read({ $0.shouldFail }) { throw FakeError.failed }
        log.write { $0.created.append(name) }
        return Project(id: "new-project", name: name, colorHex: colorHex)
    }

    func rename(projectID: String, to name: String) async throws {}

    func setArchived(projectID: String, archived: Bool) async throws {
        if log.read({ $0.shouldFail }) { throw FakeError.failed }
        log.write { $0.archived[projectID] = archived }
    }

    func members() async throws -> [Member] { [] }
    func addMember(projectID: String, userID: String) async throws {}
}

final class FakeConflictRepository: ConflictRepository, @unchecked Sendable {
    private let hub = Multicast<[ConflictRecord]>()
    private let list = Guarded<[ConflictRecord]>([])
    private let log = Guarded<(dismissed: [String], restored: [String])>(([], []))

    var dismissed: [String] { log.read { $0.dismissed } }
    var restored: [String] { log.read { $0.restored } }

    func publish(_ items: [ConflictRecord]) { list.write { $0 = items }; hub.send(items) }

    func observeConflicts(projectID: String?) -> AsyncStream<[ConflictRecord]> {
        let source = hub.stream(initial: list.read { $0 })
        return AsyncStream<[ConflictRecord]> { continuation in
            let task = Task {
                for await items in source { continuation.yield(items.filter { projectID == nil || $0.projectID == projectID }) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func dismiss(conflictID: String) async throws { log.write { $0.dismissed.append(conflictID) } }
    func restoreLocalValue(conflictID: String) async throws { log.write { $0.restored.append(conflictID) } }
}

struct FakeMemberDirectory: MemberDirectory {
    var list: [Member] = [Member(id: "alice", name: "Alice Adams"), Member(id: "bob", name: "Bob Brown")]
    func members() async -> [Member] { list }
}

final class FakeSync: SyncControlling, @unchecked Sendable {
    let subject = CurrentValueSubject<SyncStatus, Never>(SyncStatus())
    private let count = Guarded<Int>(0)
    var syncNowCalls: Int { count.read { $0 } }

    func statusUpdates() -> AsyncStream<SyncStatus> { AsyncStream { _ in } }
    func syncNow() async { count.write { $0 += 1 } }
    var statusPublisher: AnyPublisher<SyncStatus, Never> { subject.eraseToAnyPublisher() }
}

// MARK: - Coordinator spies

@MainActor final class SpyProjectsCoordinator: ProjectsCoordinating {
    private(set) var selected: [String] = []
    func projectsDidSelect(projectID: String) { selected.append(projectID) }
}

@MainActor final class SpyBoardCoordinator: BoardCoordinating {
    private(set) var selected: [String] = []
    func boardDidSelect(taskID: String) { selected.append(taskID) }
}

@MainActor final class SpyTaskDetailCoordinator: TaskDetailCoordinating {
    private(set) var finishCount = 0
    private(set) var conflictRequests: [String] = []
    func taskDetailDidFinish() { finishCount += 1 }
    func taskDetailDidRequestConflicts(taskID: String) { conflictRequests.append(taskID) }
}

@MainActor final class SpyConflictsCoordinator: ConflictsCoordinating {
    private(set) var finishCount = 0
    func conflictsDidFinish() { finishCount += 1 }
}

// MARK: - Helpers

@MainActor
func waitFor(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

func makeTask(_ id: String, _ title: String, _ status: TaskStatus = .todo, position: String, assignee: String? = nil, notes: String = "", project: String = "p1") -> TaskItem {
    TaskItem(id: id, projectID: project, title: title, notes: notes, status: status, assigneeID: assignee, position: position)
}
