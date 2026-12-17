import DesignSystem
import SwiftUI

public struct ConflictsView: View {
    @StateObject private var viewModel: ConflictsViewModel

    /// `@autoclosure` so the view model is only built the first time this view appears, not on every
    /// re-evaluation of the parent's body (`StateObject` keeps the first instance).
    public init(viewModel: @autoclosure @escaping () -> ConflictsViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    public var body: some View {
        NavigationStack {
            Group {
                if viewModel.rows.isEmpty {
                    EmptyStateView(title: "Nothing to review", message: "When a teammate edits the same thing as you at the same time, you'll see it here.", systemImage: "checkmark.circle")
                } else {
                    List {
                        Section {
                            ForEach(viewModel.rows) { row in ConflictRowView(row: row, viewModel: viewModel) }
                        } footer: {
                            Text("Everyone's devices already agree on the newest edit. Restoring yours makes it the newest edit for everyone.")
                        }
                    }
                }
            }
            .navigationTitle("Review Changes")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { viewModel.done() } }
                if viewModel.rows.count > 1 {
                    ToolbarItem(placement: .secondaryAction) {
                        Button("Keep all theirs") { Task { await viewModel.keepAllTheirs() } }
                    }
                }
            }
            .task { await viewModel.observe() }
        }
        .accessibilityIdentifier("conflicts-screen")
    }
}

private struct ConflictRowView: View {
    let row: ConflictsViewModel.Row
    @ObservedObject var viewModel: ConflictsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            Text(row.heading).font(.headline)
            Text("The \(row.fieldLabel) was changed at the same time").font(.caption).foregroundStyle(.secondary)
            valueLine(label: "Yours", value: row.mine, tint: .secondary)
            valueLine(label: "Theirs (kept)", value: row.theirs, tint: Theme.Palette.accent)
            HStack {
                Button("Keep theirs") { Task { await viewModel.keepTheirs(row) } }
                    .buttonStyle(.bordered)
                Button("Restore mine") { Task { await viewModel.restoreMine(row) } }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("restore-mine-button")
            }
            .padding(.top, Theme.Spacing.xs)
        }
        .padding(.vertical, Theme.Spacing.xs)
    }

    private func valueLine(label: String, value: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(tint).frame(width: 96, alignment: .leading)
            Text(value).font(.subheadline)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}
