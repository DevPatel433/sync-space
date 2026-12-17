import Combine
import Foundation
import SyncCore

@MainActor
public protocol BoardCoordinating: AnyObject {
    func boardDidSelect(taskID: String)
}

@MainActor
public final class BoardViewModel: ObservableObject {
    public struct Column: Identifiable, Equatable {
        public let status: TaskStatus
        public let tasks: [TaskItem]
        public var id: TaskStatus { status }
    }

    @Published public private(set) var columns: [Column] = TaskStatus.allCases.map { Column(status: $0, tasks: []) }
    @Published public private(set) var projectName = ""
    @Published public private(set) var projectColorHex = "#4F6BED"
    @Published public private(set) var memberNames: [String: String] = [:]
    @Published public private(set) var recentlyDeleted: TaskItem?
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var isLoaded = false

    @Published public var searchText = ""
    @Published public var showOnlyMine = false
    @Published public var composingStatus: TaskStatus?
    @Published public var draftTitle = ""

    public let projectID: String

    private let tasks: TaskRepository
    private let projects: ProjectRepository
    private let directory: MemberDirectory
    private let currentUserID: String
    private weak var coordinator: BoardCoordinating?
    private let undoWindow: Duration
    private let allTasks = CurrentValueSubject<[TaskItem], Never>([])
    private var cancellables = Set<AnyCancellable>()
    private var undoTask: Task<Void, Never>?

    public init(
        projectID: String,
        currentUserID: String,
        tasks: TaskRepository,
        projects: ProjectRepository,
        directory: MemberDirectory,
        coordinator: BoardCoordinating?,
        searchDebounce: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(200),
        undoWindow: Duration = .seconds(6)
    ) {
        self.projectID = projectID
        self.currentUserID = currentUserID
        self.tasks = tasks
        self.projects = projects
        self.directory = directory
        self.coordinator = coordinator
        self.undoWindow = undoWindow

        let search = $searchText.debounce(for: searchDebounce, scheduler: DispatchQueue.main).removeDuplicates().prepend("")
        Publishers.CombineLatest3(allTasks, search, $showOnlyMine)
            .map { [currentUserID] tasks, query, onlyMine in
                Self.makeColumns(tasks: tasks, query: query, onlyMineUserID: onlyMine ? currentUserID : nil)
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.columns = $0 }
            .store(in: &cancellables)
    }

    // MARK: Observation

    /// Runs for the lifetime of the screen (started from the view's `.task`, cancelled with it).
    public func observe() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeTasks() }
            group.addTask { await self.observeProject() }
            group.addTask { await self.loadMembers() }
        }
    }

    private func observeTasks() async {
        for await items in tasks.observeTasks(projectID: projectID) {
            allTasks.send(items)
            isLoaded = true
        }
    }

    private func observeProject() async {
        for await list in projects.observeProjects() {
            if let project = list.first(where: { $0.id == projectID }) {
                projectName = project.name
                projectColorHex = project.colorHex
            }
        }
    }

    private func loadMembers() async {
        let members = await directory.members()
        memberNames = Dictionary(members.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: Intents

    public func select(_ task: TaskItem) { coordinator?.boardDidSelect(taskID: task.id) }

    /// Drop handler. `targetID == nil` means "append to the end of the column".
    /// The target is resolved against the *full* (unfiltered) column, so dragging while a search is
    /// active still lands where the person pointed.
    public func drop(taskID: String, to status: TaskStatus, before targetID: String?) async {
        guard targetID != taskID else { return } // dropped on itself
        let others = allTasks.value
            .filter { $0.status == status && $0.id != taskID }
            .sorted(by: TaskItem.columnOrder)
        let index = targetID.flatMap { id in others.firstIndex(where: { $0.id == id }) } ?? others.count
        await move(taskID: taskID, to: status, atIndex: index)
    }

    /// "Move to…" from the context menu or a VoiceOver action: goes to the end of the target column.
    public func moveToEnd(of status: TaskStatus, taskID: String) async {
        await move(taskID: taskID, to: status, atIndex: Int.max)
    }

    private func move(taskID: String, to status: TaskStatus, atIndex index: Int) async {
        do { try await tasks.move(taskID: taskID, to: status, atIndex: index) }
        catch { errorMessage = "Couldn't move the task." }
    }

    // MARK: Quick add

    public func beginComposing(in status: TaskStatus) {
        composingStatus = status
        draftTitle = ""
    }

    public func cancelComposing() {
        composingStatus = nil
        draftTitle = ""
    }

    /// Creates the task and keeps the composer open for fast consecutive entry. Empty input just closes it.
    public func commitComposing() async {
        guard let status = composingStatus else { return }
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { cancelComposing(); return }
        draftTitle = ""
        do { try await tasks.createTask(projectID: projectID, title: title, status: status) }
        catch { errorMessage = "Couldn't add the task." }
    }

    // MARK: Delete with undo

    public func delete(_ task: TaskItem) async {
        do {
            try await tasks.delete(taskID: task.id)
            recentlyDeleted = task
            undoTask?.cancel()
            let window = undoWindow
            undoTask = Task { [weak self] in
                try? await Task.sleep(for: window)
                guard !Task.isCancelled else { return }
                self?.recentlyDeleted = nil
            }
        } catch {
            errorMessage = "Couldn't delete the task."
        }
    }

    public func undoDelete() async {
        guard let task = recentlyDeleted else { return }
        undoTask?.cancel()
        recentlyDeleted = nil
        do { try await tasks.restore(taskID: task.id) }
        catch { errorMessage = "Couldn't restore the task." }
    }

    public func dismissError() { errorMessage = nil }

    // MARK: Pure logic

    nonisolated static func makeColumns(tasks: [TaskItem], query: String, onlyMineUserID: String?) -> [Column] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = tasks.filter { task in
            (onlyMineUserID == nil || task.assigneeID == onlyMineUserID)
                && (trimmed.isEmpty || task.title.localizedCaseInsensitiveContains(trimmed) || task.notes.localizedCaseInsensitiveContains(trimmed))
        }
        return TaskStatus.allCases.map { status in
            Column(status: status, tasks: visible.filter { $0.status == status }.sorted(by: TaskItem.columnOrder))
        }
    }
}
