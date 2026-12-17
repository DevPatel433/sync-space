import Combine
import Foundation
import SyncCore

@MainActor
public protocol TaskDetailCoordinating: AnyObject {
    func taskDetailDidFinish()
    func taskDetailDidRequestConflicts(taskID: String)
}

/// Edits one task with autosave.
///
/// Text fields are debounced (one write per pause in typing, not per keystroke) and flushed when the
/// screen closes, so nothing is lost. Discrete fields (status, assignee, priority, due date) save at once.
///
/// When a remote change arrives for a field the person has not touched, the screen adopts it live.
/// For a field they are mid-edit on, their draft is kept and wins by being the newer write.
@MainActor
public final class TaskDetailViewModel: ObservableObject {
    @Published public var title = ""
    @Published public var notes = ""
    @Published public private(set) var status: TaskStatus = .todo
    @Published public private(set) var assigneeID: String?
    @Published public private(set) var priority: TaskPriority = .normal
    @Published public private(set) var dueDate: Date?
    @Published public private(set) var hasPendingChanges = false
    @Published public private(set) var members: [Member] = []
    @Published public private(set) var conflictCount = 0
    @Published public private(set) var isMissing = false
    @Published public var isConfirmingDelete = false
    @Published public private(set) var errorMessage: String?

    public let taskID: String
    private let tasks: TaskRepository
    private let conflicts: ConflictRepository
    private let directory: MemberDirectory
    private weak var coordinator: TaskDetailCoordinating?

    /// Last value seen from storage. Used to tell "the person edited this" from "this is just what's stored".
    private var stored: TaskItem?
    private var cancellables = Set<AnyCancellable>()
    private var isApplyingStoredValues = false

    public init(
        taskID: String,
        tasks: TaskRepository,
        conflicts: ConflictRepository,
        directory: MemberDirectory,
        coordinator: TaskDetailCoordinating?,
        autosaveDebounce: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(600)
    ) {
        self.taskID = taskID
        self.tasks = tasks
        self.conflicts = conflicts
        self.directory = directory
        self.coordinator = coordinator

        $title
            .dropFirst()
            .removeDuplicates()
            .debounce(for: autosaveDebounce, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in Task { await self?.saveTextFields() } }
            .store(in: &cancellables)

        $notes
            .dropFirst()
            .removeDuplicates()
            .debounce(for: autosaveDebounce, scheduler: DispatchQueue.main)
            .sink { [weak self] _ in Task { await self?.saveTextFields() } }
            .store(in: &cancellables)
    }

    // MARK: Observation

    public func observe() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeTask() }
            group.addTask { await self.observeConflicts() }
            group.addTask { await self.loadMembers() }
        }
    }

    private func observeTask() async {
        for await item in tasks.observeTask(id: taskID) {
            guard let item else { isMissing = true; continue }
            isMissing = false
            apply(stored: item)
        }
    }

    private func observeConflicts() async {
        for await list in conflicts.observeConflicts(projectID: stored?.projectID) {
            conflictCount = list.filter { $0.recordID == taskID }.count
        }
    }

    private func loadMembers() async { members = await directory.members() }

    /// Adopt stored values for every field the person has not edited.
    private func apply(stored incoming: TaskItem) {
        let previous = stored
        stored = incoming
        isApplyingStoredValues = true
        defer { isApplyingStoredValues = false }

        // A text field is "dirty" if its current text differs from what was last stored. Titles are
        // stored trimmed, so compare the trimmed draft or trailing spaces would look like unsaved typing.
        if previous == nil || title.trimmingCharacters(in: .whitespacesAndNewlines) == previous?.title { title = incoming.title }
        if previous == nil || notes == previous?.notes { notes = incoming.notes }
        status = incoming.status
        assigneeID = incoming.assigneeID
        priority = incoming.priority
        dueDate = incoming.dueDate
        hasPendingChanges = incoming.hasPendingChanges
    }

    // MARK: Intents

    public func setAssignee(_ id: String?) async {
        assigneeID = id // instant feedback; storage confirms on the next emission
        await save(TaskEdit(assigneeID: .some(id)))
    }

    public func setPriority(_ value: TaskPriority) async {
        priority = value
        await save(TaskEdit(priority: value))
    }

    public func setDueDate(_ date: Date?) async {
        dueDate = date
        await save(TaskEdit(dueDate: .some(date)))
    }

    public func setStatus(_ value: TaskStatus) async {
        guard value != status else { return }
        status = value
        do { try await tasks.move(taskID: taskID, to: value, atIndex: Int.max) }
        catch { errorMessage = "Couldn't change the status." }
    }

    /// Saves any text the debounce has not written yet. Call when the screen disappears.
    public func flush() async { await saveTextFields() }

    public var canSaveTitle: Bool { !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public func delete() async {
        do {
            try await tasks.delete(taskID: taskID)
            coordinator?.taskDetailDidFinish()
        } catch {
            errorMessage = "Couldn't delete the task."
        }
    }

    public func reviewConflicts() { coordinator?.taskDetailDidRequestConflicts(taskID: taskID) }
    public func close() { coordinator?.taskDetailDidFinish() }
    public func dismissError() { errorMessage = nil }

    // MARK: Saving

    private func saveTextFields() async {
        guard !isApplyingStoredValues, let stored else { return }
        var edit = TaskEdit()
        // An empty title is not saved (the field keeps the draft until the person fixes it).
        if canSaveTitle, title.trimmingCharacters(in: .whitespacesAndNewlines) != stored.title { edit.title = title }
        if notes != stored.notes { edit.notes = notes }
        await save(edit)
    }

    private func save(_ edit: TaskEdit) async {
        guard !edit.isEmpty else { return }
        do { try await tasks.update(taskID: taskID, edit: edit) }
        catch { errorMessage = "Couldn't save your changes." }
    }
}
