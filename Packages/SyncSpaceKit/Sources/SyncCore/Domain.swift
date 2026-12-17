import Foundation

/// Field names used inside `EntityRecord.fields`. One place, so the schema is greppable and typo-proof.
public enum Field {
    public static let name = "name"
    public static let colorHex = "colorHex"
    public static let archived = "archived"
    public static let title = "title"
    public static let notes = "notes"
    public static let status = "status"
    public static let assignee = "assignee"
    public static let dueDate = "dueDate"
    public static let priority = "priority"
    public static let position = "position"
    /// Tombstone. Deletes are replicated as writes so they merge like any other field and can be undone.
    public static let deleted = "deleted"
}

public enum TaskStatus: String, CaseIterable, Codable, Sendable, Identifiable {
    case todo, doing, done
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .todo: "To Do"
        case .doing: "In Progress"
        case .done: "Done"
        }
    }
}

public enum TaskPriority: Int, CaseIterable, Codable, Sendable, Comparable {
    case low = 0, normal = 1, high = 2
    public static func < (l: Self, r: Self) -> Bool { l.rawValue < r.rawValue }
    public var title: String {
        switch self {
        case .low: "Low"
        case .normal: "Normal"
        case .high: "High"
        }
    }
}

public struct Project: Identifiable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var colorHex: String
    public var isArchived: Bool
    public var lastModified: HLC?
    /// True while local edits to this project have not yet been acknowledged by the server.
    public var hasPendingChanges: Bool

    public init(id: String, name: String, colorHex: String = "#4F6BED", isArchived: Bool = false, lastModified: HLC? = nil, hasPendingChanges: Bool = false) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.isArchived = isArchived
        self.lastModified = lastModified
        self.hasPendingChanges = hasPendingChanges
    }

    public init?(record: EntityRecord, hasPendingChanges: Bool = false) {
        guard record.kind == .project, let name = record[Field.name]?.stringValue else { return nil }
        if record[Field.deleted]?.boolValue == true { return nil }
        self.init(
            id: record.id,
            name: name,
            colorHex: record[Field.colorHex]?.stringValue ?? "#4F6BED",
            isArchived: record[Field.archived]?.boolValue ?? false,
            lastModified: record.latestStamp,
            hasPendingChanges: hasPendingChanges
        )
    }
}

public struct TaskItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let projectID: String
    public var title: String
    public var notes: String
    public var status: TaskStatus
    public var assigneeID: String?
    public var dueDate: Date?
    public var priority: TaskPriority
    /// Fractional-index key; tasks sort by `(position, id)` inside a column.
    public var position: String
    public var lastModified: HLC?
    public var hasPendingChanges: Bool

    public init(id: String, projectID: String, title: String, notes: String = "", status: TaskStatus = .todo, assigneeID: String? = nil, dueDate: Date? = nil, priority: TaskPriority = .normal, position: String, lastModified: HLC? = nil, hasPendingChanges: Bool = false) {
        self.id = id
        self.projectID = projectID
        self.title = title
        self.notes = notes
        self.status = status
        self.assigneeID = assigneeID
        self.dueDate = dueDate
        self.priority = priority
        self.position = position
        self.lastModified = lastModified
        self.hasPendingChanges = hasPendingChanges
    }

    /// Returns nil for tombstoned or not-yet-complete records (e.g. only some fields have arrived).
    public init?(record: EntityRecord, hasPendingChanges: Bool = false) {
        guard record.kind == .task,
              let title = record[Field.title]?.stringValue,
              let position = record[Field.position]?.stringValue
        else { return nil }
        if record[Field.deleted]?.boolValue == true { return nil }
        self.init(
            id: record.id,
            projectID: record.projectID,
            title: title,
            notes: record[Field.notes]?.stringValue ?? "",
            status: record[Field.status]?.stringValue.flatMap(TaskStatus.init(rawValue:)) ?? .todo,
            assigneeID: record[Field.assignee]?.stringValue,
            dueDate: record[Field.dueDate]?.doubleValue.map { Date(timeIntervalSince1970: $0) },
            priority: record[Field.priority]?.intValue.flatMap(TaskPriority.init(rawValue:)) ?? .normal,
            position: position,
            lastModified: record.latestStamp,
            hasPendingChanges: hasPendingChanges
        )
    }

    /// Total order within a column. The id tiebreak makes concurrent inserts at the same spot deterministic on every device.
    public static func columnOrder(_ l: TaskItem, _ r: TaskItem) -> Bool {
        l.position == r.position ? l.id < r.id : l.position < r.position
    }
}

public struct Member: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// Recorded when a remote write replaced a local edit that had not been synced yet.
/// The merge already picked a winner (so every device agrees); this lets the user see and undo it.
public struct ConflictRecord: Identifiable, Hashable, Sendable {
    public let id: String
    public let recordID: String
    public let projectID: String
    public let field: String
    public let localValue: FieldValue
    public let remoteValue: FieldValue
    public let remoteStamp: HLC
    public let detectedAt: Date
    /// Title of the task (or name of the project) the conflict is about, captured at detection time so
    /// the notice is readable without loading the record.
    public let recordTitle: String?

    public init(id: String, recordID: String, projectID: String, field: String, localValue: FieldValue, remoteValue: FieldValue, remoteStamp: HLC, detectedAt: Date, recordTitle: String? = nil) {
        self.recordTitle = recordTitle
        self.id = id
        self.recordID = recordID
        self.projectID = projectID
        self.field = field
        self.localValue = localValue
        self.remoteValue = remoteValue
        self.remoteStamp = remoteStamp
        self.detectedAt = detectedAt
    }
}
