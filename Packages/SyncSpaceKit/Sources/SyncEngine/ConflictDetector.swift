import Foundation
import SyncCore

/// Decides which incoming remote writes are *conflicts* from the point of view of this device.
///
/// Merge already converges (newest stamp wins on every device). Detection answers a different
/// question: "did a concurrent edit by someone else just replace a value *I* wrote?" A field is
/// reported when all of the following hold:
///
/// 1. the local value was authored on this device (`stamp.node == deviceID`),
/// 2. the incoming write is newer (so it will win the merge),
/// 3. the incoming author had **not seen** our value (`incoming.prev != local.stamp`): if they had,
///    they deliberately edited on top of it, which is an ordinary update and not a conflict,
/// 4. the values actually differ (two people typing the same title is not worth an alert).
///
/// This is independent of outbox timing, so it works whether the remote edit arrives before or
/// after our own push, and it needs no server cooperation.
enum ConflictDetector {
    static func detect(
        local: EntityRecord?,
        incoming: EntityRecord,
        deviceID: String,
        ignoring silentFields: Set<String>,
        detectedAt: Date
    ) -> [ConflictRecord] {
        guard let local else { return [] }
        let merged = local.merging(incoming).record
        let title = merged[Field.title]?.stringValue ?? merged[Field.name]?.stringValue

        var conflicts: [ConflictRecord] = []
        for (field, remote) in incoming.fields.sorted(by: { $0.key < $1.key }) where !silentFields.contains(field) {
            guard let mine = local.fields[field],
                  mine.stamp.node == deviceID,
                  remote.stamp > mine.stamp,
                  remote.prev != mine.stamp,
                  remote.value != mine.value
            else { continue }
            conflicts.append(ConflictRecord(
                id: "\(incoming.id):\(field):\(remote.stamp)",
                recordID: incoming.id,
                projectID: incoming.projectID,
                field: field,
                localValue: mine.value,
                remoteValue: remote.value,
                remoteStamp: remote.stamp,
                detectedAt: detectedAt,
                recordTitle: title
            ))
        }
        return conflicts
    }
}
