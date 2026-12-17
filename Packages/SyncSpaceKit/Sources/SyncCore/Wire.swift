import Foundation

/// A locally made change waiting in the outbox. Carries only the fields that changed, each with
/// its own stamp, so replaying it any number of times is harmless (merge is idempotent).
public struct Mutation: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let recordID: String
    public let kind: EntityKind
    public let projectID: String
    public var fields: [String: Stamped]
    /// Local bookkeeping only; never sent to the server.
    public var createdAt: Date = .distantPast

    public init(id: String, recordID: String, kind: EntityKind, projectID: String, fields: [String: Stamped], createdAt: Date = .distantPast) {
        self.id = id
        self.recordID = recordID
        self.kind = kind
        self.projectID = projectID
        self.fields = fields
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, fields
        case recordID = "recordId"
        case projectID = "projectId"
    }
}

public struct PushRejection: Codable, Hashable, Sendable {
    public let id: String?
    public let reason: String

    public init(id: String?, reason: String) {
        self.id = id
        self.reason = reason
    }
}

public struct PushResponse: Codable, Hashable, Sendable {
    public let accepted: [String]
    public let rejected: [PushRejection]
    public let cursor: Int

    public init(accepted: [String], rejected: [PushRejection] = [], cursor: Int) {
        self.accepted = accepted
        self.rejected = rejected
        self.cursor = cursor
    }
}

public struct PullResponse: Codable, Hashable, Sendable {
    public let records: [EntityRecord]
    public let cursor: Int
    public let hasMore: Bool

    public init(records: [EntityRecord], cursor: Int, hasMore: Bool) {
        self.records = records
        self.cursor = cursor
        self.hasMore = hasMore
    }
}

/// Hints from the realtime channel. They carry no data: the client always converges via `pull`,
/// so a dropped or duplicated event can never leave a replica diverged.
public enum RemoteEvent: Sendable, Equatable {
    case hello(cursor: Int)
    case changed(cursor: Int, projectID: String)
}
