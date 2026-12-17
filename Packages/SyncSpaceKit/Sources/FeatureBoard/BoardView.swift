import DesignSystem
import SwiftUI
import SyncCore

public struct BoardView: View {
    @StateObject private var viewModel: BoardViewModel
    @State private var dropTarget: DropTarget?

    enum DropTarget: Equatable {
        case card(String)
        case columnEnd(TaskStatus)
    }

    /// `@autoclosure` so the view model is only built the first time this view appears, not on every
    /// re-evaluation of the parent's body (`StateObject` keeps the first instance).
    public init(viewModel: @autoclosure @escaping () -> BoardViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Theme.Spacing.m) {
                ForEach(viewModel.columns) { column in
                    ColumnView(column: column, viewModel: viewModel, dropTarget: $dropTarget)
                        // Phone-width containers show one column plus a peek of the next; wider ones use a fixed column width.
                        // (Measured from the container, not `horizontalSizeClass`, which does not exist on macOS.)
                        .containerRelativeFrame(.horizontal) { width, _ in width < 600 ? width * 0.86 : 340 }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, Theme.Spacing.l)
            .padding(.vertical, Theme.Spacing.s)
        }
        .scrollTargetBehavior(.viewAligned)
        .navigationTitle(viewModel.projectName)
        .searchable(text: $viewModel.searchText, prompt: "Search tasks")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $viewModel.showOnlyMine) { Label("My tasks", systemImage: "person.crop.circle") }
                    .toggleStyle(.button)
                    .accessibilityIdentifier("my-tasks-toggle")
            }
        }
        .overlay(alignment: .bottom) { undoBanner }
        .animation(.snappy, value: viewModel.recentlyDeleted?.id)
        .task { await viewModel.observe() }
        .alert("Something went wrong", isPresented: Binding(get: { viewModel.errorMessage != nil }, set: { if !$0 { viewModel.dismissError() } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .accessibilityIdentifier("board-screen")
    }

    @ViewBuilder private var undoBanner: some View {
        if let task = viewModel.recentlyDeleted {
            HStack {
                Text("Deleted “\(task.title)”").lineLimit(1)
                Spacer()
                Button("Undo") { Task { await viewModel.undoDelete() } }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("undo-delete-button")
            }
            .padding(Theme.Spacing.m)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .padding(Theme.Spacing.l)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct ColumnView: View {
    let column: BoardViewModel.Column
    @ObservedObject var viewModel: BoardViewModel
    @Binding var dropTarget: BoardView.DropTarget?
    @FocusState private var composerFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            header
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.s) {
                    ForEach(column.tasks) { task in card(for: task) }
                    composer
                    endDropZone
                }
                .padding(.bottom, Theme.Spacing.xl)
            }
        }
        .accessibilityIdentifier("column-\(column.status.rawValue)")
    }

    private var header: some View {
        HStack {
            Text(column.status.title).font(.headline)
            Text("\(column.tasks.count)").font(.subheadline).foregroundStyle(.secondary)
                .accessibilityLabel("\(column.tasks.count) tasks")
            Spacer()
        }
        .padding(.horizontal, Theme.Spacing.xs)
        .accessibilityAddTraits(.isHeader)
    }

    private func card(for task: TaskItem) -> some View {
        let name = task.assigneeID.map { viewModel.memberNames[$0] ?? $0 }
        return TaskCardView(task: task, assigneeName: name)
            .overlay(alignment: .top) {
                if dropTarget == .card(task.id) {
                    Capsule().fill(Theme.Palette.accent).frame(height: 3).offset(y: -Theme.Spacing.s / 2 - 1.5)
                }
            }
            .onTapGesture { viewModel.select(task) }
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("task-card-\(task.title)")
            .draggable(TaskDragPayload(taskID: task.id)) {
                TaskCardView(task: task, assigneeName: name).frame(width: 260).opacity(0.92)
            }
            .dropDestination(for: TaskDragPayload.self) { items, _ in
                guard let item = items.first else { return false }
                Haptics.drop()
                Task { await viewModel.drop(taskID: item.taskID, to: column.status, before: task.id) }
                return true
            } isTargeted: { targeted in
                if targeted { dropTarget = .card(task.id) } else if dropTarget == .card(task.id) { dropTarget = nil }
            }
            .contextMenu {
                Menu("Move to", systemImage: "arrow.right") {
                    ForEach(TaskStatus.allCases.filter { $0 != task.status }) { status in
                        Button(status.title) { Task { await viewModel.moveToEnd(of: status, taskID: task.id) } }
                    }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { Task { await viewModel.delete(task) } }
            }
            // Drag and drop is not usable with VoiceOver / Switch Control, so every move is also an accessibility action.
            .accessibilityActions {
                ForEach(TaskStatus.allCases.filter { $0 != task.status }) { status in
                    Button("Move to \(status.title)") { Task { await viewModel.moveToEnd(of: status, taskID: task.id) } }
                }
                Button("Delete") { Task { await viewModel.delete(task) } }
            }
    }

    @ViewBuilder private var composer: some View {
        if viewModel.composingStatus == column.status {
            TextField("Task title", text: $viewModel.draftTitle)
                .textFieldStyle(.roundedBorder)
                .focused($composerFocused)
                .submitLabel(.done)
                .onSubmit {
                    composerFocused = true // keep the keyboard up for the next task
                    Task { await viewModel.commitComposing() }
                }
                .onAppear { composerFocused = true }
                .onChange(of: composerFocused) { _, focused in if !focused { Task { await viewModel.commitComposing() } } }
                .accessibilityIdentifier("add-task-field")
        } else {
            Button { viewModel.beginComposing(in: column.status) } label: {
                Label("Add task", systemImage: "plus").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(Theme.Spacing.s)
            .accessibilityIdentifier("add-task-\(column.status.rawValue)")
        }
    }

    /// Blank space under the cards: dropping here appends to the column (also the only target in an empty column).
    /// It fills about half of the column's visible height, so dropping anywhere in the empty area works,
    /// not just on a thin strip.
    private var endDropZone: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical) { length, _ in max(160, length * 0.5) }
            .overlay(alignment: .top) {
                if dropTarget == .columnEnd(column.status) {
                    Capsule().fill(Theme.Palette.accent).frame(height: 3)
                }
            }
            .contentShape(Rectangle())
            .dropDestination(for: TaskDragPayload.self) { items, _ in
                guard let item = items.first else { return false }
                Haptics.drop()
                Task { await viewModel.drop(taskID: item.taskID, to: column.status, before: nil) }
                return true
            } isTargeted: { targeted in
                if targeted { dropTarget = .columnEnd(column.status) } else if dropTarget == .columnEnd(column.status) { dropTarget = nil }
            }
    }
}
