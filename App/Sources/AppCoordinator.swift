import Combine
import FeatureBoard
import FeatureProjects
import FeatureSync
import FeatureTask
import Foundation
import SyncCore

/// Owns navigation for the signed-in app and builds each screen's view model.
///
/// View models only see small `...Coordinating` protocols, so they never import SwiftUI navigation
/// types and can be tested with a spy. This class is the single place that knows how screens connect.
@MainActor
final class AppCoordinator: ObservableObject {
    enum Route: Hashable {
        case board(projectID: String)
    }

    enum Sheet: Identifiable, Equatable {
        case task(id: String)
        case conflicts(projectID: String?, recordID: String?)

        var id: String {
            switch self {
            case .task(let id): "task-\(id)"
            case .conflicts(let project, let record): "conflicts-\(project ?? "all")-\(record ?? "all")"
            }
        }
    }

    @Published var path: [Route] = []
    @Published var sheet: Sheet?

    let services: AppServices
    let syncStatus: SyncStatusViewModel
    private let signOutAction: () -> Void

    init(services: AppServices, signOut: @escaping () -> Void) {
        self.services = services
        self.signOutAction = signOut
        self.syncStatus = SyncStatusViewModel(sync: services.engine, conflicts: services.conflicts)
    }

    func signOut() { signOutAction() }

    // MARK: View model factories

    func makeProjectsViewModel() -> ProjectsViewModel {
        ProjectsViewModel(repository: services.projects, coordinator: self)
    }

    func makeBoardViewModel(projectID: String) -> BoardViewModel {
        BoardViewModel(
            projectID: projectID,
            currentUserID: services.session.userID,
            tasks: services.tasks,
            projects: services.projects,
            directory: services.directory,
            coordinator: self
        )
    }

    func makeTaskDetailViewModel(taskID: String) -> TaskDetailViewModel {
        TaskDetailViewModel(taskID: taskID, tasks: services.tasks, conflicts: services.conflicts, directory: services.directory, coordinator: self)
    }

    func makeConflictsViewModel(projectID: String?, recordID: String?) -> ConflictsViewModel {
        ConflictsViewModel(projectID: projectID, recordID: recordID, repository: services.conflicts, directory: services.directory, coordinator: self)
    }

    // MARK: Deep links

    /// `syncspace://project/<id>` or `syncspace://project/<id>/task/<id>`. Anything else is ignored.
    func handle(url: URL) {
        guard url.scheme == "syncspace", url.host == "project" else { return }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let projectID = parts.first else { return }
        let taskID = parts.count >= 3 && parts[1] == "task" ? parts[2] : nil
        open(projectID: projectID, taskID: taskID)
    }

    /// Used by deep links and by taps on push notifications.
    func open(projectID: String, taskID: String?) {
        sheet = nil
        path = [.board(projectID: projectID)]
        if let taskID { sheet = .task(id: taskID) }
    }
}

extension AppCoordinator: ProjectsCoordinating {
    func projectsDidSelect(projectID: String) { path.append(.board(projectID: projectID)) }
}

extension AppCoordinator: BoardCoordinating {
    func boardDidSelect(taskID: String) { sheet = .task(id: taskID) }
}

extension AppCoordinator: TaskDetailCoordinating {
    func taskDetailDidFinish() { sheet = nil }
    func taskDetailDidRequestConflicts(taskID: String) { sheet = .conflicts(projectID: nil, recordID: taskID) }
}

extension AppCoordinator: ConflictsCoordinating {
    func conflictsDidFinish() { sheet = nil }
}
