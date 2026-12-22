import DesignSystem
import FeatureBoard
import FeatureProjects
import FeatureSync
import FeatureTask
import SwiftUI

struct MainView: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        VStack(spacing: 0) {
            SyncStatusBar(viewModel: coordinator.syncStatus) {
                coordinator.sheet = .conflicts(projectID: nil, recordID: nil)
            }
            NavigationStack(path: $coordinator.path) {
                ProjectsView(viewModel: coordinator.makeProjectsViewModel())
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { AccountMenu(coordinator: coordinator) }
                    }
                    .navigationDestination(for: AppCoordinator.Route.self) { route in
                        switch route {
                        case .board(let projectID):
                            BoardView(viewModel: coordinator.makeBoardViewModel(projectID: projectID))
                                .task { await PushCoordinator.shared.requestAuthorizationIfNeeded() }
                        }
                    }
            }
        }
        .sheet(item: $coordinator.sheet) { sheet in
            switch sheet {
            case .task(let id):
                TaskDetailView(viewModel: coordinator.makeTaskDetailViewModel(taskID: id))
            case .conflicts(let projectID, let recordID):
                ConflictsView(viewModel: coordinator.makeConflictsViewModel(projectID: projectID, recordID: recordID))
            }
        }
    }
}

private struct AccountMenu: View {
    @ObservedObject var coordinator: AppCoordinator

    var body: some View {
        Menu {
            Text(coordinator.services.session.displayName)
            if let demo = coordinator.services.demo {
                DemoSection(demo: demo)
            }
            Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { coordinator.signOut() }
        } label: {
            Image(systemName: "person.crop.circle")
        }
        .accessibilityLabel("Account")
        .accessibilityIdentifier("account-menu")
    }
}

/// Levers for simulated modes. They exercise the real sync engine (see `DemoControls`).
private struct DemoSection: View {
    @ObservedObject var demo: DemoControls

    var body: some View {
        Section("Demo controls") {
            Toggle("Offline", systemImage: "airplane", isOn: Binding(get: { !demo.isOnline }, set: { demo.setOnline(!$0) }))
                .accessibilityIdentifier("demo-offline-toggle")
            Button("Teammate edits a task", systemImage: "person.2") { Task { await demo.simulateTeammateEdit() } }
                .accessibilityIdentifier("demo-teammate-edit")
            Button("Run conflict scenario", systemImage: "arrow.triangle.merge") { Task { await demo.runConflictScenario() } }
                .accessibilityIdentifier("demo-conflict-scenario")
        }
    }
}
