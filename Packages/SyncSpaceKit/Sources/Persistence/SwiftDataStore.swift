import Foundation
import SwiftData
import SyncCore

/// SwiftData-backed `LocalStore`.
///
/// `@ModelActor` gives this actor its own `ModelContext` bound to its executor, so all database work
/// happens off the main thread and SwiftData's non-Sendable models never cross an isolation boundary:
/// only the Sendable domain structs from `SyncCore` go in and out.
///
/// `apply(_:)` performs everything in a batch (merge-upserts, outbox changes, conflicts, cursor, clock)
/// against one context and commits with a single `save()`, so a crash or a failure can never leave an
/// edit without its queued mutation. On error the context is rolled back.
@ModelActor
public actor SwiftDataStore: LocalStore {
    private let changeStream = Multicast<StoreChange>()

    private enum MetaKey {
        static let cursor = "cursor"
        static let clock = "clock"
        static let mutationSequence = "mutationSequence"
    }

    public func apply(_ batch: StoreBatch) async throws {
        var change = StoreChange()
        do {
            for incoming in batch.upsertRecords {
                if let existing = try recordEntity(id: incoming.id) {
                    let merged = try existing.domain().merging(incoming).record
                    try existing.overwrite(with: merged)
                } else {
                    modelContext.insert(try RecordEntity(record: incoming))
                }
                change.projectIDs.insert(incoming.projectID)
                change.kinds.insert(incoming.kind)
            }

            if !batch.enqueue.isEmpty {
                var sequence = try intMeta(MetaKey.mutationSequence) ?? 0
                for mutation in batch.enqueue {
                    sequence += 1
                    modelContext.insert(MutationEntity(
                        id: mutation.id, sequence: sequence, recordID: mutation.recordID,
                        kindRaw: mutation.kind.rawValue, projectID: mutation.projectID,
                        fieldsJSON: try Coding.encoder.encode(mutation.fields), createdAt: mutation.createdAt
                    ))
                }
                try setMeta(MetaKey.mutationSequence, int: sequence)
                change.outboxChanged = true
            }

            if !batch.dequeue.isEmpty {
                let ids = Array(batch.dequeue)
                let doomed = try modelContext.fetch(FetchDescriptor<MutationEntity>(predicate: #Predicate { ids.contains($0.id) }))
                doomed.forEach { modelContext.delete($0) }
                change.outboxChanged = true
            }

            for conflict in batch.conflicts {
                let id = conflict.id
                var descriptor = FetchDescriptor<ConflictEntity>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard try modelContext.fetch(descriptor).isEmpty else { continue } // already known (maybe dismissed)
                modelContext.insert(ConflictEntity(
                    id: conflict.id, recordID: conflict.recordID, projectID: conflict.projectID, field: conflict.field,
                    localJSON: try Coding.encoder.encode(conflict.localValue), remoteJSON: try Coding.encoder.encode(conflict.remoteValue),
                    remoteStamp: conflict.remoteStamp.description, detectedAt: conflict.detectedAt,
                    recordTitle: conflict.recordTitle
                ))
                change.conflictsChanged = true
            }

            for id in batch.dismissedConflicts {
                var descriptor = FetchDescriptor<ConflictEntity>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                if let entity = try modelContext.fetch(descriptor).first, !entity.isDismissed {
                    entity.isDismissed = true
                    change.conflictsChanged = true
                }
            }

            if let cursor = batch.cursor {
                try setMeta(MetaKey.cursor, int: max(cursor, try intMeta(MetaKey.cursor) ?? 0))
            }
            if let state = batch.clockState {
                let existing = try stringMeta(MetaKey.clock).flatMap(HLC.init)
                try setMeta(MetaKey.clock, string: max(existing ?? state, state).description)
            }

            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }
        changeStream.send(change)
    }

    public func record(id: String) async throws -> EntityRecord? {
        try recordEntity(id: id)?.domain()
    }

    public func records(kind: EntityKind, projectID: String?) async throws -> [EntityRecord] {
        let kindRaw = kind.rawValue
        let descriptor: FetchDescriptor<RecordEntity>
        if let projectID {
            descriptor = FetchDescriptor(predicate: #Predicate { $0.kindRaw == kindRaw && $0.projectID == projectID })
        } else {
            descriptor = FetchDescriptor(predicate: #Predicate { $0.kindRaw == kindRaw })
        }
        return try modelContext.fetch(descriptor).map { try $0.domain() }
    }

    public func pendingMutations() async throws -> [Mutation] {
        let descriptor = FetchDescriptor<MutationEntity>(sortBy: [SortDescriptor(\.sequence)])
        return try modelContext.fetch(descriptor).map { try $0.domain() }
    }

    public func cursor() async throws -> Int { try intMeta(MetaKey.cursor) ?? 0 }

    public func conflicts() async throws -> [ConflictRecord] {
        let descriptor = FetchDescriptor<ConflictEntity>(predicate: #Predicate { $0.isDismissed == false })
        return try modelContext.fetch(descriptor).compactMap { try $0.domain() }
    }

    public func clockState() async throws -> HLC? {
        try stringMeta(MetaKey.clock).flatMap(HLC.init)
    }

    public nonisolated func changes() -> AsyncStream<StoreChange> { changeStream.stream() }

    // MARK: Helpers

    private func recordEntity(id: String) throws -> RecordEntity? {
        var descriptor = FetchDescriptor<RecordEntity>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func meta(_ key: String) throws -> MetaEntity? {
        var descriptor = FetchDescriptor<MetaEntity>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return try modelContext.fetch(descriptor).first
    }

    private func intMeta(_ key: String) throws -> Int? { try meta(key)?.intValue }
    private func stringMeta(_ key: String) throws -> String? { try meta(key)?.stringValue }

    private func setMeta(_ key: String, int: Int) throws {
        if let row = try meta(key) { row.intValue = int } else { modelContext.insert(MetaEntity(key: key, intValue: int)) }
    }

    private func setMeta(_ key: String, string: String) throws {
        if let row = try meta(key) { row.stringValue = string } else { modelContext.insert(MetaEntity(key: key, stringValue: string)) }
    }
}
