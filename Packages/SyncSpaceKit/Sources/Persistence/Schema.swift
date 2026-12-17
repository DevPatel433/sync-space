import Foundation
import SwiftData
import SyncCore

/// Version 1 of the on-disk schema.
///
/// Records keep their replicated fields as one JSON blob next to a few indexed-by-predicate columns
/// (`id`, `kind`, `projectID`). That is deliberate: the set of fields is owned by the sync protocol and
/// will grow, and a blob means adding a field never needs a store migration, while queries
/// that matter (by project and kind) still hit real columns.
///
/// Adding a real column later = introduce `SyncSchemaV2`, add a `MigrationStage.lightweight` (or
/// `.custom`) to `SyncMigrationPlan`, and nothing else in the app changes.
enum SyncSchemaV1: VersionedSchema {
    static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }

    static var models: [any PersistentModel.Type] {
        [RecordEntity.self, MutationEntity.self, ConflictEntity.self, MetaEntity.self]
    }

    @Model
    final class RecordEntity {
        @Attribute(.unique) var id: String
        var kindRaw: String
        var projectID: String
        var fieldsJSON: Data
        var serverSeq: Int?

        init(id: String, kindRaw: String, projectID: String, fieldsJSON: Data, serverSeq: Int?) {
            self.id = id
            self.kindRaw = kindRaw
            self.projectID = projectID
            self.fieldsJSON = fieldsJSON
            self.serverSeq = serverSeq
        }
    }

    /// The outbox. `sequence` preserves creation order, which the engine relies on when coalescing.
    @Model
    final class MutationEntity {
        @Attribute(.unique) var id: String
        var sequence: Int
        var recordID: String
        var kindRaw: String
        var projectID: String
        var fieldsJSON: Data
        var createdAt: Date

        init(id: String, sequence: Int, recordID: String, kindRaw: String, projectID: String, fieldsJSON: Data, createdAt: Date) {
            self.id = id
            self.sequence = sequence
            self.recordID = recordID
            self.kindRaw = kindRaw
            self.projectID = projectID
            self.fieldsJSON = fieldsJSON
            self.createdAt = createdAt
        }
    }

    /// Dismissed conflicts are kept (flagged) so the same remote write is not surfaced again on the next pull.
    @Model
    final class ConflictEntity {
        @Attribute(.unique) var id: String
        var recordID: String
        var projectID: String
        var field: String
        var localJSON: Data
        var remoteJSON: Data
        var remoteStamp: String
        var detectedAt: Date
        var isDismissed: Bool
        var recordTitle: String?

        init(id: String, recordID: String, projectID: String, field: String, localJSON: Data, remoteJSON: Data, remoteStamp: String, detectedAt: Date, isDismissed: Bool = false, recordTitle: String? = nil) {
            self.recordTitle = recordTitle
            self.id = id
            self.recordID = recordID
            self.projectID = projectID
            self.field = field
            self.localJSON = localJSON
            self.remoteJSON = remoteJSON
            self.remoteStamp = remoteStamp
            self.detectedAt = detectedAt
            self.isDismissed = isDismissed
        }
    }

    /// Small key/value rows: sync cursor, persisted HLC, outbox sequence counter.
    @Model
    final class MetaEntity {
        @Attribute(.unique) var key: String
        var intValue: Int?
        var stringValue: String?

        init(key: String, intValue: Int? = nil, stringValue: String? = nil) {
            self.key = key
            self.intValue = intValue
            self.stringValue = stringValue
        }
    }
}

typealias RecordEntity = SyncSchemaV1.RecordEntity
typealias MutationEntity = SyncSchemaV1.MutationEntity
typealias ConflictEntity = SyncSchemaV1.ConflictEntity
typealias MetaEntity = SyncSchemaV1.MetaEntity

enum SyncMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SyncSchemaV1.self] }
    static var stages: [MigrationStage] { [] }
}

// MARK: - Domain <-> entity mapping

enum Coding {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    static let decoder = JSONDecoder()
}

extension RecordEntity {
    convenience init(record: EntityRecord) throws {
        self.init(id: record.id, kindRaw: record.kind.rawValue, projectID: record.projectID, fieldsJSON: try Coding.encoder.encode(record.fields), serverSeq: record.serverSeq)
    }

    func domain() throws -> EntityRecord {
        guard let kind = EntityKind(rawValue: kindRaw) else { throw PersistenceError.corrupt("unknown kind \(kindRaw)") }
        return EntityRecord(id: id, kind: kind, projectID: projectID, fields: try Coding.decoder.decode([String: Stamped].self, from: fieldsJSON), serverSeq: serverSeq)
    }

    func overwrite(with record: EntityRecord) throws {
        fieldsJSON = try Coding.encoder.encode(record.fields)
        serverSeq = record.serverSeq
    }
}

extension MutationEntity {
    func domain() throws -> Mutation {
        guard let kind = EntityKind(rawValue: kindRaw) else { throw PersistenceError.corrupt("unknown kind \(kindRaw)") }
        return Mutation(id: id, recordID: recordID, kind: kind, projectID: projectID, fields: try Coding.decoder.decode([String: Stamped].self, from: fieldsJSON), createdAt: createdAt)
    }
}

extension ConflictEntity {
    func domain() throws -> ConflictRecord? {
        guard let stamp = HLC(remoteStamp) else { return nil }
        return ConflictRecord(
            id: id, recordID: recordID, projectID: projectID, field: field,
            localValue: try Coding.decoder.decode(FieldValue.self, from: localJSON),
            remoteValue: try Coding.decoder.decode(FieldValue.self, from: remoteJSON),
            remoteStamp: stamp, detectedAt: detectedAt, recordTitle: recordTitle
        )
    }
}

public enum PersistenceError: Error, Equatable {
    case corrupt(String)
}
