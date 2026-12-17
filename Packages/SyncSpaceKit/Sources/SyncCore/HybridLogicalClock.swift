import Foundation

/// A Hybrid Logical Clock timestamp.
///
/// Wire format: `"<15-digit wall ms>-<4-hex counter>-<nodeID>"`. Fixed-width fields mean the
/// textual form sorts identically to the causal order, so it is safe to compare in SQL, JSON
/// diffs or on the server. Ordering is `(wall, counter, node)`, which gives every write in the
/// system a unique, totally ordered stamp (nodes never collide) without trusting wall clocks
/// to agree across devices.
public struct HLC: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let wall: Int64
    public let counter: UInt16
    public let node: String

    public init(wall: Int64, counter: UInt16, node: String) {
        self.wall = wall
        self.counter = counter
        self.node = node
    }

    /// Parses the wire format. Returns `nil` for anything malformed.
    public init?(_ string: String) {
        let parts = string.split(separator: "-", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 15, let wall = Int64(parts[0]),
              parts[1].count == 4, let counter = UInt16(parts[1], radix: 16),
              !parts[2].isEmpty
        else { return nil }
        self.init(wall: wall, counter: counter, node: String(parts[2]))
    }

    public static func < (lhs: HLC, rhs: HLC) -> Bool {
        (lhs.wall, lhs.counter, lhs.node) < (rhs.wall, rhs.counter, rhs.node)
    }

    public var description: String {
        let w = String(wall)
        let c = String(counter, radix: 16)
        return String(repeating: "0", count: max(0, 15 - w.count)) + w
            + "-" + String(repeating: "0", count: max(0, 4 - c.count)) + c
            + "-" + node
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = HLC(raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid HLC stamp: \(raw)")
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Generates strictly increasing `HLC` stamps for one node.
///
/// A value type on purpose: it is owned by the `SyncEngine` actor, so no locking is needed, and
/// its `latest` value is persisted with every write so stamps stay monotonic across launches
/// even if the device clock was set backwards while the app was closed.
public struct HLClock: Sendable {
    public let node: String
    private var wall: Int64
    private var counter: UInt16

    public init(node: String, restoring last: HLC? = nil) {
        self.node = node
        self.wall = last?.wall ?? 0
        self.counter = last?.counter ?? 0
    }

    public var latest: HLC { HLC(wall: wall, counter: counter, node: node) }

    /// Stamp a local event (a user edit).
    public mutating func tick(physicalMillis: Int64) -> HLC {
        if physicalMillis > wall {
            wall = physicalMillis
            counter = 0
        } else {
            advanceCounter()
        }
        return latest
    }

    /// Fold in a remote stamp so that any later local write sorts after everything we have seen.
    public mutating func observe(_ remote: HLC, physicalMillis: Int64) {
        let newWall = max(physicalMillis, wall, remote.wall)
        if newWall == wall && newWall == remote.wall {
            counter = max(counter, remote.counter)
            advanceCounter()
        } else if newWall == wall {
            advanceCounter()
        } else if newWall == remote.wall {
            counter = remote.counter
            wall = newWall
            advanceCounter()
        } else {
            wall = newWall
            counter = 0
        }
    }

    private mutating func advanceCounter() {
        if counter == UInt16.max {
            // 65k events inside one millisecond: borrow the next millisecond rather than trap.
            wall += 1
            counter = 0
        } else {
            counter += 1
        }
    }
}
