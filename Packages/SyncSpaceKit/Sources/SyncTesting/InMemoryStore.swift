import Foundation
import SyncCore

/// A `LocalStore` that lives in memory. It is the reference implementation of the store contract:
/// `StoreContractTests` run the same assertions against this and the SwiftData store.
public actor InMemoryStore: LocalStore {
    private var records: [String: EntityRecord] = [:]
    private var queue: [Mutation] = []
    private var conflictsByID: [String: ConflictRecord] = [:]
    private var dismissed: Set<String> = []
    private var cursorValue = 0
    private var clock: HLC?
    private let changeStream = Multicast<StoreChange>()

    public init() {}

    public func apply(_ batch: StoreBatch) async throws {
        var change = StoreChange()

        for incoming in batch.upsertRecords {
            let merged = records[incoming.id]?.merging(incoming).record ?? incoming
            records[incoming.id] = merged
            change.projectIDs.insert(incoming.projectID)
            change.kinds.insert(incoming.kind)
        }
        if !batch.enqueue.isEmpty {
            queue.append(contentsOf: batch.enqueue)
            change.outboxChanged = true
        }
        if !batch.dequeue.isEmpty {
            queue.removeAll { batch.dequeue.contains($0.id) }
            change.outboxChanged = true
        }
        for conflict in batch.conflicts where !dismissed.contains(conflict.id) {
            conflictsByID[conflict.id] = conflict
            change.conflictsChanged = true
        }
        for id in batch.dismissedConflicts {
            dismissed.insert(id)
            if conflictsByID.removeValue(forKey: id) != nil { change.conflictsChanged = true }
        }
        if let cursor = batch.cursor { cursorValue = max(cursorValue, cursor) }
        if let state = batch.clockState { clock = max(clock ?? state, state) }

        changeStream.send(change)
    }

    public func record(id: String) async throws -> EntityRecord? { records[id] }

    public func records(kind: EntityKind, projectID: String?) async throws -> [EntityRecord] {
        records.values.filter { $0.kind == kind && (projectID == nil || $0.projectID == projectID) }
    }

    public func pendingMutations() async throws -> [Mutation] { queue }
    public func cursor() async throws -> Int { cursorValue }
    public func conflicts() async throws -> [ConflictRecord] { Array(conflictsByID.values) }
    public func clockState() async throws -> HLC? { clock }

    public nonisolated func changes() -> AsyncStream<StoreChange> { changeStream.stream() }
}
