import Foundation

/// A scalar stored in a record field. Encodes as a bare JSON scalar so the wire format stays simple.
public enum FieldValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported field value") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        }
    }

    /// Numbers compare by value, not by case: JSON has one number type, so `.double(2)` written locally comes
    /// back from the server as `.int(2)`. Without this, re-saving an unchanged due date would look like an edit.
    public static func == (lhs: FieldValue, rhs: FieldValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): true
        case (.bool(let a), .bool(let b)): a == b
        case (.string(let a), .string(let b)): a == b
        case (.int(let a), .int(let b)): a == b
        case (.double(let a), .double(let b)): a == b
        case (.int(let a), .double(let b)), (.double(let b), .int(let a)): Double(a) == b
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .null: hasher.combine(0)
        case .bool(let v): hasher.combine(1); hasher.combine(v)
        case .string(let v): hasher.combine(2); hasher.combine(v)
        case .int(let v): hasher.combine(3); hasher.combine(Double(v))
        case .double(let v): hasher.combine(3); hasher.combine(v)
        }
    }

    public var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    public var intValue: Int? { if case .int(let v) = self { v } else { nil } }
    public var doubleValue: Double? {
        switch self {
        case .double(let v): v
        case .int(let v): Double(v)
        default: nil
        }
    }
    public var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
}

/// A value together with the HLC stamp of the write that produced it (a last-writer-wins register).
public struct Stamped: Hashable, Sendable, Codable {
    public var value: FieldValue
    public var stamp: HLC
    /// Stamp of the value this write replaced *as the author saw it* (nil for the first write of a field).
    ///
    /// Merge ignores it (only `stamp` decides winners), but it records causality: when a remote write
    /// arrives over a local value whose stamp is not this write's `prev`, the author never saw our value,
    /// so the two edits were concurrent. That is what separates a real conflict from an ordinary update.
    public var prev: HLC?

    public init(value: FieldValue, stamp: HLC, prev: HLC? = nil) {
        self.value = value
        self.stamp = stamp
        self.prev = prev
    }
}

public enum EntityKind: String, Codable, Sendable, CaseIterable {
    case project
    case task
}

/// The unit of replication: a bag of independently versioned fields.
///
/// Because every field is its own last-writer-wins register, concurrent edits to *different*
/// fields of one task (you retitle it while a teammate reassigns it) both survive, and edits to
/// the *same* field resolve deterministically on every device.
public struct EntityRecord: Hashable, Sendable, Codable, Identifiable {
    public let id: String
    public let kind: EntityKind
    public let projectID: String
    public var fields: [String: Stamped]
    /// Server-assigned sequence number of the last change (nil until the server has seen the record).
    public var serverSeq: Int?

    public init(id: String, kind: EntityKind, projectID: String, fields: [String: Stamped] = [:], serverSeq: Int? = nil) {
        self.id = id
        self.kind = kind
        self.projectID = projectID
        self.fields = fields
        self.serverSeq = serverSeq
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, fields
        case projectID = "projectId"
        case serverSeq = "seq"
    }

    public subscript(field: String) -> FieldValue? { fields[field]?.value }
}

public struct MergeOutcome: Sendable {
    public var record: EntityRecord
    /// Names of fields where the incoming write won.
    public var adopted: Set<String>

    public init(record: EntityRecord, adopted: Set<String>) {
        self.record = record
        self.adopted = adopted
    }
}

public extension EntityRecord {
    /// Per-field max-by-stamp merge. Commutative, associative and idempotent, so replicas converge
    /// regardless of delivery order, duplication or batching.
    func merging(fields incoming: [String: Stamped]) -> MergeOutcome {
        var merged = self
        var adopted = Set<String>()
        for (name, candidate) in incoming {
            if let current = merged.fields[name], current.stamp >= candidate.stamp { continue }
            merged.fields[name] = candidate
            adopted.insert(name)
        }
        return MergeOutcome(record: merged, adopted: adopted)
    }

    func merging(_ incoming: EntityRecord) -> MergeOutcome {
        var outcome = merging(fields: incoming.fields)
        if let seq = incoming.serverSeq { outcome.record.serverSeq = max(seq, outcome.record.serverSeq ?? 0) }
        return outcome
    }

    /// The newest stamp on any field (used as the record's "last modified" time).
    var latestStamp: HLC? { fields.values.map(\.stamp).max() }
}
