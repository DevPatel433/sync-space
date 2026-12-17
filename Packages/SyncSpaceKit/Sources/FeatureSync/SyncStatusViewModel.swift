import Combine
import Foundation
import SyncCore

/// Drives the status bar and conflict badge. Built on the Combine view of the engine's status so the
/// "Syncing…" state can be debounced: sub-second syncs never flash a banner.
@MainActor
public final class SyncStatusViewModel: ObservableObject {
    @Published public private(set) var presentation = SyncStatusPresentation.make(from: SyncStatus())
    @Published public private(set) var conflictCount = 0

    private let sync: SyncControlling
    private let conflicts: ConflictRepository
    private var cancellables = Set<AnyCancellable>()
    private var conflictTask: Task<Void, Never>?

    public init(sync: SyncControlling, conflicts: ConflictRepository, syncingFlashSuppression: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(400)) {
        self.sync = sync
        self.conflicts = conflicts

        // Suppress short-lived `.syncing` states: only show the progress banner if it lasts.
        // Every status other than `.syncing` is passed through at once. A `.syncing` status is held back
        // for the suppression window, and `switchToLatest` cancels that pending delivery the moment any
        // newer status arrives, so a sync that finishes inside the window shows nothing at all (not even
        // a stale "Syncing…" appearing after it ended).
        sync.statusPublisher
            .map { status -> AnyPublisher<SyncStatus, Never> in
                guard status.state == .syncing else { return Just(status).eraseToAnyPublisher() }
                return Just(status).delay(for: syncingFlashSuppression, scheduler: DispatchQueue.main).eraseToAnyPublisher()
            }
            .switchToLatest()
            .receive(on: DispatchQueue.main)
            .map { SyncStatusPresentation.make(from: $0) }
            .removeDuplicates()
            .sink { [weak self] in self?.presentation = $0 }
            .store(in: &cancellables)
    }

    public func observeConflicts() async {
        for await list in conflicts.observeConflicts(projectID: nil) {
            conflictCount = list.count
        }
    }

    public func retry() async { await sync.syncNow() }
}
