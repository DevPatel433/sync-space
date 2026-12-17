import Foundation
import SyncCore

/// Pure mapping from engine status to what the person sees. No UI types, so it is trivially unit-testable.
public struct SyncStatusPresentation: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case neutral, progress, warning, error }

    public var text: String
    public var systemImage: String
    public var tone: Tone
    /// When true the bar is shown; a fully synced, idle state shows nothing (calm UI).
    public var isVisible: Bool

    public init(text: String, systemImage: String, tone: Tone, isVisible: Bool) {
        self.text = text
        self.systemImage = systemImage
        self.tone = tone
        self.isVisible = isVisible
    }

    public static func make(from status: SyncStatus, now: Date = Date()) -> SyncStatusPresentation {
        let pending = status.pendingChanges
        let pendingText = pending == 1 ? "1 change" : "\(pending) changes"

        switch status.state {
        case .idle where pending == 0:
            return .init(text: "All changes synced", systemImage: "checkmark.icloud", tone: .neutral, isVisible: false)
        case .idle:
            return .init(text: "\(pendingText) waiting to sync", systemImage: "icloud.and.arrow.up", tone: .neutral, isVisible: true)
        case .syncing:
            return .init(text: pending > 0 ? "Syncing \(pendingText)…" : "Syncing…", systemImage: "arrow.triangle.2.circlepath.icloud", tone: .progress, isVisible: true)
        case .offline:
            return .init(
                text: pending > 0 ? "Offline · \(pendingText) will sync when you're back online" : "Offline · changes are saved on this device",
                systemImage: "icloud.slash", tone: .warning, isVisible: true
            )
        case .retrying(let attempt, let next):
            let seconds = max(0, Int(next.timeIntervalSince(now).rounded(.up)))
            return .init(text: "Sync paused (attempt \(attempt)). Retrying in \(seconds)s", systemImage: "exclamationmark.icloud", tone: .warning, isVisible: true)
        case .failed(let message):
            return .init(text: message, systemImage: "xmark.icloud", tone: .error, isVisible: true)
        }
    }
}

/// Human wording for conflict notices.
public enum ConflictFormatting {
    public static func fieldLabel(_ field: String) -> String {
        switch field {
        case Field.title: "title"
        case Field.notes: "notes"
        case Field.status: "status"
        case Field.assignee: "assignee"
        case Field.dueDate: "due date"
        case Field.priority: "priority"
        case Field.name: "name"
        case Field.colorHex: "colour"
        case Field.archived: "archived state"
        default: field
        }
    }

    public static func display(_ value: FieldValue, field: String, memberNames: [String: String] = [:]) -> String {
        switch (field, value) {
        case (_, .null): return "none"
        case (Field.status, .string(let raw)): return TaskStatus(rawValue: raw)?.title ?? raw
        case (Field.priority, .int(let raw)): return TaskPriority(rawValue: raw)?.title ?? String(raw)
        case (Field.assignee, .string(let id)): return memberNames[id] ?? id
        case (Field.dueDate, .double(let seconds)):
            return Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .omitted)
        case (_, .string(let text)): return text.isEmpty ? "empty" : text
        case (_, .bool(let flag)): return flag ? "yes" : "no"
        case (_, .int(let number)): return String(number)
        case (_, .double(let number)): return String(number)
        }
    }
}
