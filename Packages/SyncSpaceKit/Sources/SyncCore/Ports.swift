import Foundation

// MARK: - Remote

public enum RemoteError: Error, Equatable, Sendable {
    case offline
    case unauthorized
    case server(status: Int, code: String?)
    case invalidResponse

    /// Whether retrying later could succeed. Permanent errors must not be retried forever.
    public var isTransient: Bool {
        switch self {
        case .offline: true
        case .unauthorized, .invalidResponse: false
        case .server(let status, _): status >= 500 || status == 429 || status == 408
        }
    }
}

/// The server as seen by the sync engine. REST in production (`Networking`), an in-process
/// loopback server in tests and demo mode (`SyncTesting`).
public protocol RemoteAPI: Sendable {
    func push(deviceID: String, mutations: [Mutation]) async throws -> PushResponse
    func pull(since cursor: Int, limit: Int) async throws -> PullResponse
    func events(deviceID: String) -> AsyncThrowingStream<RemoteEvent, Error>
    func members() async throws -> [Member]
    func addMember(projectID: String, userID: String) async throws
    func registerDevice(deviceID: String, apnsToken: String) async throws
}

// MARK: - Local persistence

/// One atomic unit of local change. Everything in a batch commits together or not at all, which is
/// what makes the outbox transactional: an edit and its queued mutation can never be separated by a crash.
public struct StoreBatch: Sendable {
    /// Merge-upserts: the store folds each record's fields into the existing one *by stamp, inside
    /// its own transaction*. Callers may therefore pass only the fields that changed, and an
    /// interleaved write (actor reentrancy, background sync) can never be lost to a stale read-modify-write.
    public var upsertRecords: [EntityRecord] = []
    public var enqueue: [Mutation] = []
    public var dequeue: Set<String> = []
    public var cursor: Int?
    public var conflicts: [ConflictRecord] = []
    public var dismissedConflicts: Set<String> = []
    public var clockState: HLC?

    public init(upsertRecords: [EntityRecord] = [], enqueue: [Mutation] = [], dequeue: Set<String> = [], cursor: Int? = nil, conflicts: [ConflictRecord] = [], dismissedConflicts: Set<String> = [], clockState: HLC? = nil) {
        self.upsertRecords = upsertRecords
        self.enqueue = enqueue
        self.dequeue = dequeue
        self.cursor = cursor
        self.conflicts = conflicts
        self.dismissedConflicts = dismissedConflicts
        self.clockState = clockState
    }
}

/// What changed in the store, emitted after each committed batch so repositories can refresh.
public struct StoreChange: Sendable, Equatable {
    public var projectIDs: Set<String>
    public var kinds: Set<EntityKind>
    public var outboxChanged: Bool
    public var conflictsChanged: Bool

    public init(projectIDs: Set<String> = [], kinds: Set<EntityKind> = [], outboxChanged: Bool = false, conflictsChanged: Bool = false) {
        self.projectIDs = projectIDs
        self.kinds = kinds
        self.outboxChanged = outboxChanged
        self.conflictsChanged = conflictsChanged
    }
}

public protocol LocalStore: Sendable {
    func apply(_ batch: StoreBatch) async throws

    func record(id: String) async throws -> EntityRecord?
    func records(kind: EntityKind, projectID: String?) async throws -> [EntityRecord]
    /// Outbox in creation order.
    func pendingMutations() async throws -> [Mutation]
    func cursor() async throws -> Int
    func conflicts() async throws -> [ConflictRecord]
    func clockState() async throws -> HLC?

    /// A stream that yields after every committed batch.
    func changes() -> AsyncStream<StoreChange>
}

// MARK: - Environment seams (so tests are deterministic and fast)

public protocol TimeSource: Sendable {
    func now() -> Date
}

public struct SystemTime: TimeSource {
    public init() {}
    public func now() -> Date { Date() }
}

public extension TimeSource {
    func nowMillis() -> Int64 { Int64((now().timeIntervalSince1970 * 1000).rounded()) }
}

public protocol IDGenerating: Sendable {
    func newID() -> String
}

public struct UUIDGenerator: IDGenerating {
    public init() {}
    /// Lowercase so ids compare identically in Swift, JSON and the server.
    public func newID() -> String { UUID().uuidString.lowercased() }
}

public protocol Sleeping: Sendable {
    func sleep(for duration: Duration) async throws
}

public struct TaskSleeper: Sleeping {
    public init() {}
    public func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

/// Network reachability as a stream of "is online" values.
public protocol ConnectivityMonitoring: Sendable {
    var updates: AsyncStream<Bool> { get }
}
