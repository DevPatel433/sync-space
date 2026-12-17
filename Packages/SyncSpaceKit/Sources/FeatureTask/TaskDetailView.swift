import DesignSystem
import SwiftUI
import SyncCore

public struct TaskDetailView: View {
    @StateObject private var viewModel: TaskDetailViewModel

    /// `@autoclosure` so the view model is only built the first time this view appears, not on every
    /// re-evaluation of the parent's body (`StateObject` keeps the first instance).
    public init(viewModel: @autoclosure @escaping () -> TaskDetailViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    public var body: some View {
        NavigationStack {
            Group {
                if viewModel.isMissing {
                    EmptyStateView(title: "Task not found", message: "It may have been deleted by a teammate.", systemImage: "questionmark.folder")
                } else {
                    form
                }
            }
            .navigationTitle("Task")
            .navigationBarTitleDisplayModeInline()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { viewModel.close() }.accessibilityIdentifier("task-done-button") }
                ToolbarItem(placement: .status) {
                    if viewModel.hasPendingChanges { Label("Waiting to sync", systemImage: "icloud.and.arrow.up").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .task { await viewModel.observe() }
            .onDisappear { Task { await viewModel.flush() } }
            .confirmationDialog("Delete this task?", isPresented: $viewModel.isConfirmingDelete, titleVisibility: .visible) {
                Button("Delete Task", role: .destructive) { Task { await viewModel.delete() } }
            }
            .alert("Something went wrong", isPresented: Binding(get: { viewModel.errorMessage != nil }, set: { if !$0 { viewModel.dismissError() } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
        }
        .accessibilityIdentifier("task-detail-screen")
    }

    private var form: some View {
        Form {
            if viewModel.conflictCount > 0 {
                Section {
                    Button { viewModel.reviewConflicts() } label: {
                        Label(viewModel.conflictCount == 1 ? "A teammate changed this at the same time as you" : "\(viewModel.conflictCount) changes were made at the same time as yours", systemImage: "arrow.triangle.merge")
                    }
                    .accessibilityIdentifier("task-conflict-row")
                }
            }

            Section("Title") {
                TextField("Title", text: $viewModel.title, axis: .vertical)
                    .accessibilityIdentifier("task-title-field")
                if !viewModel.canSaveTitle {
                    Text("A title is required.").font(.caption).foregroundStyle(Theme.Palette.danger)
                }
            }

            Section("Details") {
                Picker("Status", selection: Binding(get: { viewModel.status }, set: { value in Task { await viewModel.setStatus(value) } })) {
                    ForEach(TaskStatus.allCases) { Text($0.title).tag($0) }
                }
                Picker("Priority", selection: Binding(get: { viewModel.priority }, set: { value in Task { await viewModel.setPriority(value) } })) {
                    ForEach(TaskPriority.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Picker("Assignee", selection: Binding(get: { viewModel.assigneeID }, set: { value in Task { await viewModel.setAssignee(value) } })) {
                    Text("Unassigned").tag(String?.none)
                    ForEach(viewModel.members) { Text($0.name).tag(Optional($0.id)) }
                }
                .accessibilityIdentifier("task-assignee-picker")
                DueDateRow(date: viewModel.dueDate) { date in Task { await viewModel.setDueDate(date) } }
            }

            Section("Notes") {
                TextEditor(text: $viewModel.notes)
                    .frame(minHeight: 120)
                    .accessibilityIdentifier("task-notes-field")
            }

            Section {
                Button("Delete Task", role: .destructive) { viewModel.isConfirmingDelete = true }
                    .accessibilityIdentifier("task-delete-button")
            }
        }
    }
}

private struct DueDateRow: View {
    let date: Date?
    let onChange: (Date?) -> Void

    var body: some View {
        Toggle("Due date", isOn: Binding(get: { date != nil }, set: { onChange($0 ? (date ?? Calendar.current.date(byAdding: .day, value: 1, to: Date())) : nil) }))
        if let date {
            DatePicker("Due", selection: Binding(get: { date }, set: { onChange($0) }), displayedComponents: .date)
        }
    }
}

private extension View {
    @ViewBuilder func navigationBarTitleDisplayModeInline() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}
