import Foundation
#if canImport(Combine)
import Combine
#endif

/// A partial edit to a task. `nil` means "leave unchanged". Clearable fields use a double
/// optional: `.some(nil)` clears the value, `nil` leaves it alone.
public struct TaskEdit: Sendable, Equatable {
    public var title: String?
    public var notes: String?
    public var assigneeID: String??
    public var dueDate: Date??
    public var priority: TaskPriority?

    public init(title: String? = nil, notes: String? = nil, assigneeID: String?? = nil, dueDate: Date?? = nil, priority: TaskPriority? = nil) {
        self.title = title
        self.notes = notes
        self.assigneeID = assigneeID
        self.dueDate = dueDate
        self.priority = priority
    }

    public var isEmpty: Bool { self == TaskEdit() }
}

public protocol ProjectRepository: Sendable {
    /// Emits the current list immediately and again after every change (local or synced).
    func observeProjects() -> AsyncStream<[Project]>
    @discardableResult func createProject(name: String, colorHex: String) async throws -> Project
    func rename(projectID: String, to name: String) async throws
    func setArchived(projectID: String, archived: Bool) async throws
    func members() async throws -> [Member]
    func addMember(projectID: String, userID: String) async throws
}

public protocol TaskRepository: Sendable {
    func observeTasks(projectID: String) -> AsyncStream<[TaskItem]>
    func observeTask(id: String) -> AsyncStream<TaskItem?>
    /// Appends to the end of the column.
    @discardableResult func createTask(projectID: String, title: String, status: TaskStatus) async throws -> TaskItem
    func update(taskID: String, edit: TaskEdit) async throws
    /// Moves a task into `status` at `index` among the *other* tasks of that column. One field write, no renumbering.
    func move(taskID: String, to status: TaskStatus, atIndex index: Int) async throws
    func delete(taskID: String) async throws
    func restore(taskID: String) async throws
}

/// Who can be assigned work. Cached: returns the last known list when offline and never throws,
/// so screens can resolve assignee names without handling network errors.
public protocol MemberDirectory: Sendable {
    func members() async -> [Member]
}

public protocol ConflictRepository: Sendable {
    func observeConflicts(projectID: String?) -> AsyncStream<[ConflictRecord]>
    /// Accept the merge result and clear the notice.
    func dismiss(conflictID: String) async throws
    /// Re-apply the local value as a brand-new edit (fresh stamp), so it wins everywhere.
    func restoreLocalValue(conflictID: String) async throws
}

// MARK: - Sync status

public enum SyncState: Sendable, Equatable {
    case idle
    case syncing
    case offline
    case retrying(attempt: Int, nextAttemptAt: Date)
    case failed(message: String)
}

public struct SyncStatus: Sendable, Equatable {
    public var state: SyncState
    public var pendingChanges: Int
    public var lastSyncedAt: Date?

    public init(state: SyncState = .idle, pendingChanges: Int = 0, lastSyncedAt: Date? = nil) {
        self.state = state
        self.pendingChanges = pendingChanges
        self.lastSyncedAt = lastSyncedAt
    }

    public var isFullySynced: Bool { state == .idle && pendingChanges == 0 }
}

public protocol SyncControlling: Sendable {
    /// Current status first, then every change.
    func statusUpdates() -> AsyncStream<SyncStatus>
    /// Trigger a push/pull cycle now (pull-to-refresh, background wake-up, app foregrounding).
    func syncNow() async
    #if canImport(Combine)
    /// Combine view of the same status, for view models that compose it with other publishers.
    var statusPublisher: AnyPublisher<SyncStatus, Never> { get }
    #endif
}
