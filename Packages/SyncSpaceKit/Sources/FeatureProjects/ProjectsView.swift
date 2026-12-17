import DesignSystem
import SwiftUI
import SyncCore

public struct ProjectsView: View {
    @StateObject private var viewModel: ProjectsViewModel

    /// `@autoclosure` so the view model is only built the first time this view appears, not on every
    /// re-evaluation of the parent's body (`StateObject` keeps the first instance).
    public init(viewModel: @autoclosure @escaping () -> ProjectsViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    public var body: some View {
        Group {
            if viewModel.isLoaded && viewModel.visibleProjects.isEmpty {
                EmptyStateView(
                    title: viewModel.searchText.isEmpty ? "No projects yet" : "No matches",
                    message: viewModel.searchText.isEmpty ? "Create a project to start planning. It works offline too." : "Try a different search.",
                    systemImage: "square.stack.3d.up"
                )
            } else {
                List {
                    ForEach(viewModel.visibleProjects) { project in
                        Button { viewModel.select(project) } label: { ProjectRow(project: project) }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing) {
                                Button(project.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox") {
                                    Task { await viewModel.setArchived(project, archived: !project.isArchived) }
                                }
                                .tint(.orange)
                            }
                            .accessibilityIdentifier("project-row-\(project.name)")
                    }
                }
                .insetGroupedListStyle()
            }
        }
        .navigationTitle("Projects")
        .searchable(text: $viewModel.searchText, prompt: "Search projects")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("New Project", systemImage: "plus") { viewModel.isPresentingNewProject = true }
                    .accessibilityIdentifier("new-project-button")
            }
            ToolbarItem(placement: .secondaryAction) {
                Toggle("Show archived", isOn: $viewModel.showArchived)
            }
        }
        .sheet(isPresented: $viewModel.isPresentingNewProject) { NewProjectSheet(viewModel: viewModel) }
        .task { await viewModel.observe() }
        .alert("Something went wrong", isPresented: Binding(get: { viewModel.errorMessage != nil }, set: { if !$0 { viewModel.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }
}

private struct ProjectRow: View {
    let project: Project

    var body: some View {
        HStack(spacing: Theme.Spacing.m) {
            Circle().fill(Color(hex: project.colorHex)).frame(width: 14, height: 14)
            Text(project.name).font(.headline).foregroundStyle(project.isArchived ? .secondary : .primary)
            Spacer()
            if project.hasPendingChanges { PendingDot() }
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct NewProjectSheet: View {
    @ObservedObject var viewModel: ProjectsViewModel

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Project name", text: $viewModel.newProjectName)
                        .accessibilityIdentifier("new-project-name-field")
                        .submitLabel(.done)
                }
                Section("Colour") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: Theme.Spacing.m) {
                        ForEach(Theme.Palette.projectColors, id: \.self) { hex in
                            Circle()
                                .fill(Color(hex: hex))
                                .frame(width: 36, height: 36)
                                .overlay { if hex == viewModel.newProjectColor { Image(systemName: "checkmark").foregroundStyle(.white).bold() } }
                                .onTapGesture { viewModel.newProjectColor = hex }
                                .accessibilityAddTraits(hex == viewModel.newProjectColor ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, Theme.Spacing.xs)
                }
            }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayModeInline()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { viewModel.isPresentingNewProject = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") { Task { await viewModel.createProject() } }
                        .disabled(!viewModel.canCreateProject)
                        .accessibilityIdentifier("create-project-button")
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private extension View {
    /// `.insetGrouped` is iOS-only; like the helper below, this keeps the package compiling on macOS (used by `swift test`).
    @ViewBuilder func insetGroupedListStyle() -> some View {
        #if os(iOS)
        listStyle(.insetGrouped)
        #else
        self
        #endif
    }

    /// `navigationBarTitleDisplayMode` is iOS-only; this keeps the package compiling on macOS (used by `swift test`).
    @ViewBuilder func navigationBarTitleDisplayModeInline() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
