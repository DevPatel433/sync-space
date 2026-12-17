import DesignSystem
import SwiftUI
import SyncCore

struct TaskCardView: View {
    let task: TaskItem
    let assigneeName: String?
    var now: Date = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(alignment: .firstTextBaseline) {
                Text(task.title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                Spacer(minLength: 0)
                if task.hasPendingChanges { PendingDot() }
            }
            HStack(spacing: Theme.Spacing.s) {
                if task.priority == .high { Pill("High", systemImage: "flame", tint: Theme.Palette.danger) }
                if let due = task.dueDate { Pill(due.formatted(.dateTime.day().month(.abbreviated)), systemImage: "calendar", tint: isOverdue(due) ? Theme.Palette.danger : .secondary) }
                Spacer(minLength: 0)
                if let assigneeName { AvatarView(name: assigneeName, size: 22) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardStyle()
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
    }

    private func isOverdue(_ due: Date) -> Bool { task.status != .done && due < now }

    private var accessibilityDescription: String {
        var parts = [task.title, task.status.title]
        if task.priority == .high { parts.append("High priority") }
        if let due = task.dueDate { parts.append("Due \(due.formatted(date: .abbreviated, time: .omitted))") }
        if let assigneeName { parts.append("Assigned to \(assigneeName)") }
        if task.hasPendingChanges { parts.append("Waiting to sync") }
        return parts.joined(separator: ", ")
    }
}
