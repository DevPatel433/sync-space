import Combine
import Foundation
import SyncCore

/// Navigation intents of the projects screen. The view model never touches navigation APIs; whoever
/// owns the navigation stack (the app's coordinator) implements this. That is the "C" in MVVM-C.
@MainActor
public protocol ProjectsCoordinating: AnyObject {
    func projectsDidSelect(projectID: String)
}

@MainActor
public final class ProjectsViewModel: ObservableObject {
    @Published public private(set) var visibleProjects: [Project] = []
    @Published public private(set) var isLoaded = false
    @Published public var searchText = ""
    @Published public var showArchived = false
    @Published public var isPresentingNewProject = false
    @Published public var newProjectName = ""
    @Published public var newProjectColor = "#4F6BED"
    @Published public private(set) var errorMessage: String?

    private let repository: ProjectRepository
    private weak var coordinator: ProjectsCoordinating?
    private let allProjects = CurrentValueSubject<[Project], Never>([])
    private var cancellables = Set<AnyCancellable>()

    public init(repository: ProjectRepository, coordinator: ProjectsCoordinating?, searchDebounce: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(250)) {
        self.repository = repository
        self.coordinator = coordinator

        // Combine: debounce typing, then recompute the visible list whenever any input changes.
        let search = $searchText
            .debounce(for: searchDebounce, scheduler: DispatchQueue.main)
            .removeDuplicates()
            .prepend("")

        Publishers.CombineLatest3(allProjects, search, $showArchived)
            .map { projects, query, showArchived in
                Self.filter(projects, query: query, showArchived: showArchived)
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.visibleProjects = $0 }
            .store(in: &cancellables)
    }

    /// Start observing the local database. Called from the view's `.task`, so it is cancelled with the view.
    public func observe() async {
        for await projects in repository.observeProjects() {
            allProjects.send(projects)
            isLoaded = true
        }
    }

    public func select(_ project: Project) {
        coordinator?.projectsDidSelect(projectID: project.id)
    }

    public var canCreateProject: Bool {
        !newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func createProject() async {
        guard canCreateProject else { return }
        do {
            let project = try await repository.createProject(name: newProjectName, colorHex: newProjectColor)
            isPresentingNewProject = false
            newProjectName = ""
            coordinator?.projectsDidSelect(projectID: project.id)
        } catch {
            errorMessage = "Couldn't create the project."
        }
    }

    public func setArchived(_ project: Project, archived: Bool) async {
        do { try await repository.setArchived(projectID: project.id, archived: archived) }
        catch { errorMessage = "Couldn't update the project." }
    }

    public func dismissError() { errorMessage = nil }

    nonisolated static func filter(_ projects: [Project], query: String, showArchived: Bool) -> [Project] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return projects.filter { project in
            (showArchived || !project.isArchived)
                && (trimmed.isEmpty || project.name.localizedCaseInsensitiveContains(trimmed))
        }
    }
}
