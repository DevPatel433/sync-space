import Foundation
import SyncCore

extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// One wire mutation covering several queued ones for the same record.
struct CoalescedMutation: Equatable {
    var wire: Mutation
    var sourceIDs: [String]
}

enum OutboxCoalescer {
    /// Collapses queued mutations per record, keeping the newest stamp for each field.
    /// The surviving write keeps the *earliest* `prev` of the chain it replaces: the intermediate
    /// local stamps were never seen by anyone else, so the base other devices must recognise is the
    /// one the first queued edit started from. Otherwise sequential edits would look concurrent.
    ///
    /// Typing a title produces dozens of edits; sending one patch per record keeps payloads small.
    /// The wire id is the id of the *last* source mutation: if a retry happens after more edits were
    /// queued, the id changes with the content, so the server's idempotency check can never swallow
    /// newer data, while an identical replay keeps the same id and is deduplicated.
    static func coalesce(_ queue: [Mutation]) -> [CoalescedMutation] {
        var order: [String] = []
        var groups: [String: CoalescedMutation] = [:]
        for m in queue {
            if var group = groups[m.recordID] {
                for (name, candidate) in m.fields {
                    guard let current = group.wire.fields[name] else {
                        group.wire.fields[name] = candidate
                        continue
                    }
                    if current.stamp >= candidate.stamp { continue }
                    var newer = candidate
                    newer.prev = current.prev
                    group.wire.fields[name] = newer
                }
                group.wire = Mutation(id: m.id, recordID: group.wire.recordID, kind: group.wire.kind, projectID: group.wire.projectID, fields: group.wire.fields, createdAt: group.wire.createdAt)
                group.sourceIDs.append(m.id)
                groups[m.recordID] = group
            } else {
                order.append(m.recordID)
                groups[m.recordID] = CoalescedMutation(wire: m, sourceIDs: [m.id])
            }
        }
        return order.compactMap { groups[$0] }
    }
}
