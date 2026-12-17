import CoreTransferable
import Foundation
import UniformTypeIdentifiers

public extension UTType {
    /// Declared as an exported type in the app's Info.plist (see `App/project.yml`), so drags carry a
    /// private type instead of plain text and cannot be dropped into unrelated apps as a string.
    static let syncSpaceTaskReference = UTType(exportedAs: "com.syncspace.task-reference")
}

/// What travels during a drag: just the task's id. The receiving column looks the task up locally,
/// so the payload is tiny and never goes stale.
public struct TaskDragPayload: Codable, Hashable, Transferable, Sendable {
    public let taskID: String

    public init(taskID: String) { self.taskID = taskID }

    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .syncSpaceTaskReference)
    }
}
