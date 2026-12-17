import DesignSystem
import SwiftUI
import SyncCore

/// A slim banner that appears only when there is something worth saying (offline, syncing for a
/// while, retrying, failed). A fully synced state shows nothing, which keeps the UI calm.
public struct SyncStatusBar: View {
    @ObservedObject private var viewModel: SyncStatusViewModel
    private let onConflictsTap: () -> Void

    public init(viewModel: SyncStatusViewModel, onConflictsTap: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onConflictsTap = onConflictsTap
    }

    public var body: some View {
        VStack(spacing: Theme.Spacing.xs) {
            if viewModel.presentation.isVisible {
                HStack(spacing: Theme.Spacing.s) {
                    Image(systemName: viewModel.presentation.systemImage)
                    Text(viewModel.presentation.text).font(.footnote).lineLimit(2)
                    Spacer(minLength: 0)
                    if viewModel.presentation.tone == .error || viewModel.presentation.tone == .warning {
                        Button("Retry") { Task { await viewModel.retry() } }
                            .font(.footnote.weight(.semibold))
                    }
                }
                .foregroundStyle(tint)
                .padding(.horizontal, Theme.Spacing.l)
                .padding(.vertical, Theme.Spacing.s)
                .background(tint.opacity(0.12))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("sync-status-bar")
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if viewModel.conflictCount > 0 {
                Button(action: onConflictsTap) {
                    Label(
                        viewModel.conflictCount == 1 ? "1 edit was replaced by a teammate" : "\(viewModel.conflictCount) edits were replaced by teammates",
                        systemImage: "arrow.triangle.merge"
                    )
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Spacing.l)
                    .padding(.vertical, Theme.Spacing.s)
                    .background(Theme.Palette.accent.opacity(0.12))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("conflicts-banner")
            }
        }
        .animation(.snappy, value: viewModel.presentation)
        .task { await viewModel.observeConflicts() }
    }

    private var tint: Color {
        switch viewModel.presentation.tone {
        case .neutral: .secondary
        case .progress: Theme.Palette.accent
        case .warning: Theme.Palette.warning
        case .error: Theme.Palette.danger
        }
    }
}
