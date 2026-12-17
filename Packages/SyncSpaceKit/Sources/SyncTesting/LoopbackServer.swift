import Foundation
import SyncCore

/// An in-process server with the same semantics as `backend/src/store.js`: per-project ACL,
/// idempotent mutation ids, field-level LWW merge, monotonically increasing sequence numbers.
/// Lets engine tests run several "devices" against one server with no sockets and no sleeps.
public actor InMemoryServer {
    struct ServerEvent: Sendable {
        var memberIDs: Set<String>
        var originDeviceID: String
        var event: RemoteEvent
    }

    private var seq = 0
    private var records: [String: EntityRecord] = [:]
    private var processed: Set<String> = []
    private var projects: [String: (owner: String, members: Set<String>)] = [:]
    private var users: [String: Member] = [:]
    private let eventBus = Multicast<ServerEvent>()

    /// Every mutation id the server has seen (including duplicates), for asserting on retries.
    public private(set) var receivedMutationCount = 0

    public init(users: [Member] = []) {
        for user in users { self.users[user.id] = user }
    }

    public func addUser(_ member: Member) { users[member.id] = member }
    public func allMembers() -> [Member] { users.values.sorted { $0.id < $1.id } }
    public func record(id: String) -> EntityRecord? { records[id] }
    public var currentSeq: Int { seq }

    public func addMember(actor: String, projectID: String, userID: String) throws {
        guard let project = projects[projectID], project.owner == actor else { throw RemoteError.server(status: 403, code: "forbidden") }
        guard users[userID] != nil else { throw RemoteError.server(status: 404, code: "unknown_user") }
        projects[projectID]?.members.insert(userID)
    }

    /// Loads fixtures as `userID` (demo mode, tests). Same rules as a real push, including ACL.
    @discardableResult
    public func seed(as userID: String, mutations: [Mutation]) -> PushResponse {
        push(userID: userID, deviceID: "seed", mutations: mutations)
    }

    func push(userID: String, deviceID: String, mutations: [Mutation]) -> PushResponse {
        var accepted: [String] = []
        var rejected: [PushRejection] = []
        var touched: [String: Int] = [:]

        for m in mutations {
            receivedMutationCount += 1
            if processed.contains(m.id) { accepted.append(m.id); continue }
            if m.kind == .project {
                guard m.projectID == m.recordID else { rejected.append(.init(id: m.id, reason: "project_id_mismatch")); continue }
                if projects[m.recordID] == nil { projects[m.recordID] = (owner: userID, members: [userID]) }
            }
            guard projects[m.projectID]?.members.contains(userID) == true else {
                rejected.append(.init(id: m.id, reason: "forbidden")); continue
            }
            let existing = records[m.recordID]
            let incoming = EntityRecord(id: m.recordID, kind: m.kind, projectID: m.projectID, fields: m.fields)
            let outcome = existing?.merging(incoming) ?? MergeOutcome(record: incoming, adopted: Set(incoming.fields.keys))
            processed.insert(m.id)
            accepted.append(m.id)
            guard !outcome.adopted.isEmpty else { continue }
            seq += 1
            var record = outcome.record
            record.serverSeq = seq
            records[record.id] = record
            touched[m.projectID] = seq
        }

        for (projectID, cursor) in touched {
            eventBus.send(ServerEvent(memberIDs: projects[projectID]?.members ?? [], originDeviceID: deviceID, event: .changed(cursor: cursor, projectID: projectID)))
        }
        return PushResponse(accepted: accepted, rejected: rejected, cursor: seq)
    }

    func pull(userID: String, since: Int, limit: Int) -> PullResponse {
        let visible = records.values
            .filter { ($0.serverSeq ?? 0) > since && projects[$0.projectID]?.members.contains(userID) == true }
            .sorted { ($0.serverSeq ?? 0) < ($1.serverSeq ?? 0) }
        let page = Array(visible.prefix(limit))
        return PullResponse(records: page, cursor: page.last?.serverSeq ?? since, hasMore: visible.count > page.count)
    }

    nonisolated func serverEvents() -> AsyncStream<ServerEvent> { eventBus.stream() }
}

/// A `RemoteAPI` for one user on one device, talking to an `InMemoryServer` through a switchable network.
public struct LoopbackRemote: RemoteAPI {
    public let server: InMemoryServer
    public let userID: String
    public let network: NetworkSwitch
    public let failures: FailureInjector
    public let registeredTokens: RegisteredTokens

    /// Collects push tokens registered through this remote (the server side of `registerDevice`).
    public final class RegisteredTokens: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]
        public init() {}
        func set(_ deviceID: String, _ token: String) { lock.lock(); values[deviceID] = token; lock.unlock() }
        public subscript(deviceID: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[deviceID] }
    }

    public init(server: InMemoryServer, userID: String, network: NetworkSwitch = NetworkSwitch(), failures: FailureInjector = FailureInjector()) {
        self.server = server
        self.userID = userID
        self.network = network
        self.failures = failures
        self.registeredTokens = RegisteredTokens()
    }

    private func gate() throws {
        guard network.isOnline else { throw RemoteError.offline }
        try failures.checkpoint()
    }

    public func push(deviceID: String, mutations: [Mutation]) async throws -> PushResponse {
        try gate()
        let response = await server.push(userID: userID, deviceID: deviceID, mutations: mutations)
        try failures.responseCheckpoint() // applied on the server, but the client never hears back
        return response
    }

    public func pull(since cursor: Int, limit: Int) async throws -> PullResponse {
        try gate()
        return await server.pull(userID: userID, since: cursor, limit: limit)
    }

    public func events(deviceID: String) -> AsyncThrowingStream<RemoteEvent, Error> {
        let source = server.serverEvents()
        let userID = self.userID
        let network = self.network
        return AsyncThrowingStream { continuation in
            guard network.isOnline else {
                continuation.finish(throwing: RemoteError.offline)
                return
            }
            let server = self.server
            let task = Task {
                // Like the real server, say hello first so a (re)connecting client catches up on anything it missed.
                continuation.yield(.hello(cursor: await server.currentSeq))
                for await item in source where item.memberIDs.contains(userID) && item.originDeviceID != deviceID {
                    continuation.yield(item.event)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func members() async throws -> [Member] {
        try gate()
        return await server.allMembers()
    }

    public func addMember(projectID: String, userID: String) async throws {
        try gate()
        try await server.addMember(actor: self.userID, projectID: projectID, userID: userID)
    }

    public func registerDevice(deviceID: String, apnsToken: String) async throws {
        try gate()
        registeredTokens.set(deviceID, apnsToken)
    }
}
