import Foundation
import SyncCore

public enum RepositoryError: Error, Equatable, Sendable {
    case notFound
    case invalidTitle
}

/// Turns "the store changed" notifications into a stream of freshly loaded values.
/// The change subscription is created *before* the first load, so no change can slip between them.
struct Observation {
    let store: LocalStore

    func stream<Value: Sendable>(
        filter: @escaping @Sendable (StoreChange) -> Bool,
        load: @escaping @Sendable () async throws -> Value
    ) -> AsyncStream<Value> {
        let changes = store.changes()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                // do/catch, not `try?`: when `Value` is itself optional (observeTask), `try?` flattens a
                // legitimate `nil` ("no such task") into "failed" and the emission would be silently dropped.
                do { continuation.yield(try await load()) } catch {}
                for await change in changes where filter(change) {
                    do { continuation.yield(try await load()) } catch {}
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Projects

public final class DefaultProjectRepository: ProjectRepository {
    private let store: LocalStore
    private let engine: SyncEngine
    private let remote: RemoteAPI
    private let ids: IDGenerating

    public init(store: LocalStore, engine: SyncEngine, remote: RemoteAPI, ids: IDGenerating = UUIDGenerator()) {
        self.store = store
        self.engine = engine
        self.remote = remote
        self.ids = ids
    }

    public func observeProjects() -> AsyncStream<[Project]> {
        let store = self.store
        return Observation(store: store).stream(
            filter: { $0.kinds.contains(.project) || $0.outboxChanged },
            load: {
                let pending = Set(try await store.pendingMutations().map(\.recordID))
                return try await store.records(kind: .project, projectID: nil)
                    .compactMap { Project(record: $0, hasPendingChanges: pending.contains($0.id)) }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        )
    }

    @discardableResult
    public func createProject(name: String, colorHex: String) async throws -> Project {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidTitle }
        let id = ids.newID()
        try await engine.write(kind: .project, id: id, projectID: id, changes: [
            Field.name: .string(trimmed),
            Field.colorHex: .string(colorHex),
            Field.archived: .bool(false),
        ])
        return Project(id: id, name: trimmed, colorHex: colorHex, hasPendingChanges: true)
    }

    public func rename(projectID: String, to name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidTitle }
        try await engine.write(kind: .project, id: projectID, projectID: projectID, changes: [Field.name: .string(trimmed)])
    }

    public func setArchived(projectID: String, archived: Bool) async throws {
        try await engine.write(kind: .project, id: projectID, projectID: projectID, changes: [Field.archived: .bool(archived)])
    }

    public func members() async throws -> [Member] { try await remote.members() }

    public func addMember(projectID: String, userID: String) async throws {
        try await remote.addMember(projectID: projectID, userID: userID)
    }
}

// MARK: - Tasks

public final class DefaultTaskRepository: TaskRepository {
    private let store: LocalStore
    private let engine: SyncEngine
    private let ids: IDGenerating

    public init(store: LocalStore, engine: SyncEngine, ids: IDGenerating = UUIDGenerator()) {
        self.store = store
        self.engine = engine
        self.ids = ids
    }

    public func observeTasks(projectID: String) -> AsyncStream<[TaskItem]> {
        let store = self.store
        return Observation(store: store).stream(
            filter: { ($0.kinds.contains(.task) && $0.projectIDs.contains(projectID)) || $0.outboxChanged },
            load: { try await Self.loadTasks(store: store, projectID: projectID) }
        )
    }

    public func observeTask(id: String) -> AsyncStream<TaskItem?> {
        let store = self.store
        return Observation(store: store).stream(
            filter: { $0.kinds.contains(.task) || $0.outboxChanged },
            load: {
                guard let record = try await store.record(id: id) else { return nil }
                let pending = Set(try await store.pendingMutations().map(\.recordID))
                return TaskItem(record: record, hasPendingChanges: pending.contains(id))
            }
        )
    }

    @discardableResult
    public func createTask(projectID: String, title: String, status: TaskStatus) async throws -> TaskItem {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RepositoryError.invalidTitle }
        let column = try await Self.loadTasks(store: store, projectID: projectID).filter { $0.status == status }
        let position = try FractionalIndex.between(column.last?.position, nil)
        let id = ids.newID()
        try await engine.write(kind: .task, id: id, projectID: projectID, changes: [
            Field.title: .string(trimmed),
            Field.notes: .string(""),
            Field.status: .string(status.rawValue),
            Field.priority: .int(TaskPriority.normal.rawValue),
            Field.position: .string(position),
        ])
        return TaskItem(id: id, projectID: projectID, title: trimmed, status: status, position: position, hasPendingChanges: true)
    }

    public func update(taskID: String, edit: TaskEdit) async throws {
        guard let record = try await store.record(id: taskID) else { throw RepositoryError.notFound }
        var changes: [String: FieldValue] = [:]
        if let title = edit.title {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw RepositoryError.invalidTitle }
            changes[Field.title] = .string(trimmed)
        }
        if let notes = edit.notes { changes[Field.notes] = .string(notes) }
        if let assignee = edit.assigneeID { changes[Field.assignee] = assignee.map(FieldValue.string) ?? .null }
        if let due = edit.dueDate { changes[Field.dueDate] = due.map { .double($0.timeIntervalSince1970) } ?? .null }
        if let priority = edit.priority { changes[Field.priority] = .int(priority.rawValue) }
        guard !changes.isEmpty else { return }
        try await engine.write(kind: .task, id: taskID, projectID: record.projectID, changes: changes)
    }

    public func move(taskID: String, to status: TaskStatus, atIndex index: Int) async throws {
        guard let record = try await store.record(id: taskID), let current = TaskItem(record: record) else { throw RepositoryError.notFound }
        let full = try await Self.loadTasks(store: store, projectID: record.projectID).filter { $0.status == status }
        if current.status == status, full.firstIndex(where: { $0.id == taskID }) == index { return }

        let others = full.filter { $0.id != taskID }
        let slot = min(max(index, 0), others.count)
        let lower = slot > 0 ? others[slot - 1].position : nil
        var upper = slot < others.count ? others[slot].position : nil
        if let lower, let u = upper, lower >= u {
            // Concurrent inserts at the same spot can yield equal keys (ordered by id). Place after that run.
            upper = others[slot...].first(where: { $0.position > lower })?.position
        }
        let key = try FractionalIndex.between(lower, upper)
        try await engine.write(kind: .task, id: taskID, projectID: record.projectID, changes: [
            Field.status: .string(status.rawValue),
            Field.position: .string(key),
        ])
    }

    public func delete(taskID: String) async throws {
        guard let record = try await store.record(id: taskID) else { throw RepositoryError.notFound }
        try await engine.write(kind: .task, id: taskID, projectID: record.projectID, changes: [Field.deleted: .bool(true)])
    }

    public func restore(taskID: String) async throws {
        guard let record = try await store.record(id: taskID) else { throw RepositoryError.notFound }
        try await engine.write(kind: .task, id: taskID, projectID: record.projectID, changes: [Field.deleted: .bool(false)])
    }

    private static func loadTasks(store: LocalStore, projectID: String) async throws -> [TaskItem] {
        let pending = Set(try await store.pendingMutations().map(\.recordID))
        return try await store.records(kind: .task, projectID: projectID)
            .compactMap { TaskItem(record: $0, hasPendingChanges: pending.contains($0.id)) }
            .sorted(by: TaskItem.columnOrder)
    }
}

// MARK: - Conflicts

public final class DefaultConflictRepository: ConflictRepository {
    private let store: LocalStore
    private let engine: SyncEngine

    public init(store: LocalStore, engine: SyncEngine) {
        self.store = store
        self.engine = engine
    }

    public func observeConflicts(projectID: String?) -> AsyncStream<[ConflictRecord]> {
        let store = self.store
        return Observation(store: store).stream(
            filter: { $0.conflictsChanged },
            load: {
                try await store.conflicts()
                    .filter { projectID == nil || $0.projectID == projectID }
                    .sorted { $0.detectedAt > $1.detectedAt }
            }
        )
    }

    public func dismiss(conflictID: String) async throws {
        try await engine.dismissConflict(id: conflictID)
    }

    public func restoreLocalValue(conflictID: String) async throws {
        guard let conflict = try await store.conflicts().first(where: { $0.id == conflictID }) else { throw RepositoryError.notFound }
        try await engine.rewrite(recordID: conflict.recordID, field: conflict.field, value: conflict.localValue)
        try await engine.dismissConflict(id: conflictID)
    }
}
