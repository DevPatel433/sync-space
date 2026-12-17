import Combine
import Foundation
import SyncCore

@MainActor
public protocol ConflictsCoordinating: AnyObject {
    func conflictsDidFinish()
}

@MainActor
public final class ConflictsViewModel: ObservableObject {
    public struct Row: Identifiable, Equatable {
        public let id: String
        public let heading: String
        public let fieldLabel: String
        public let mine: String
        public let theirs: String
        public let detectedAt: Date
    }

    @Published public private(set) var rows: [Row] = []
    @Published public private(set) var errorMessage: String?

    private let projectID: String?
    private let recordID: String?
    private let repository: ConflictRepository
    private let directory: MemberDirectory
    private weak var coordinator: ConflictsCoordinating?

    /// - Parameters:
    ///   - projectID: limit to one project (nil = all).
    ///   - recordID: limit to one task (used from the task detail screen).
    public init(projectID: String?, recordID: String? = nil, repository: ConflictRepository, directory: MemberDirectory, coordinator: ConflictsCoordinating?) {
        self.projectID = projectID
        self.recordID = recordID
        self.repository = repository
        self.directory = directory
        self.coordinator = coordinator
    }

    public func observe() async {
        for await conflicts in repository.observeConflicts(projectID: projectID) {
            let names = Dictionary((await directory.members()).map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
            rows = conflicts
                .filter { recordID == nil || $0.recordID == recordID }
                .map { Self.row(for: $0, names: names) }
        }
    }

    public func keepTheirs(_ row: Row) async { await run { try await self.repository.dismiss(conflictID: row.id) } }
    public func restoreMine(_ row: Row) async { await run { try await self.repository.restoreLocalValue(conflictID: row.id) } }

    public func keepAllTheirs() async {
        for row in rows { await keepTheirs(row) }
    }

    public func done() { coordinator?.conflictsDidFinish() }

    private func run(_ operation: @escaping () async throws -> Void) async {
        do { try await operation() } catch { errorMessage = "That didn't work. Please try again." }
    }

    nonisolated static func row(for conflict: ConflictRecord, names: [String: String]) -> Row {
        Row(
            id: conflict.id,
            heading: conflict.recordTitle ?? "Item",
            fieldLabel: ConflictFormatting.fieldLabel(conflict.field),
            mine: ConflictFormatting.display(conflict.localValue, field: conflict.field, memberNames: names),
            theirs: ConflictFormatting.display(conflict.remoteValue, field: conflict.field, memberNames: names),
            detectedAt: conflict.detectedAt
        )
    }
}
