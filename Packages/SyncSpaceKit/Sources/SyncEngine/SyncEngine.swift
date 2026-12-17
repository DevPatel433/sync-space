import Foundation
import SyncCore
#if canImport(Combine)
import Combine
#endif

/// The offline-first sync engine.
///
/// Design in one paragraph: every user edit is a local, instantly visible write that is stamped
/// with a Hybrid Logical Clock and committed *atomically* together with a queued mutation
/// (transactional outbox). Whenever the network allows, the engine pushes the outbox (idempotent,
/// coalesced per record), then pulls server changes since its cursor and merges them field by field
/// (last-writer-wins per field), recording a `ConflictRecord` whenever a remote write replaced a local
/// edit that had not synced yet. All mutable state lives in this actor, so there is exactly one writer.
public actor SyncEngine: SyncControlling {
    public struct Configuration: Sendable {
        public var deviceID: String
        public var pushBatchSize: Int
        public var pullPageSize: Int
        public var retry: RetryPolicy

        public init(deviceID: String, pushBatchSize: Int = 100, pullPageSize: Int = 500, retry: RetryPolicy = RetryPolicy()) {
            self.deviceID = deviceID
            self.pushBatchSize = pushBatchSize
            self.pullPageSize = pullPageSize
            self.retry = retry
        }
    }

    /// Fields that are replicated but not meaningful to show a person in a conflict notice.
    private static let silentFields: Set<String> = [Field.position, Field.deleted]

    private let store: LocalStore
    private let remote: RemoteAPI
    private let time: TimeSource
    private let ids: IDGenerating
    private let sleeper: Sleeping
    private let connectivity: ConnectivityMonitoring?
    private let config: Configuration
    private let jitter: @Sendable () -> Double
    private let statusCenter = SyncStatusCenter()

    private var clock: HLClock?
    private var isOnline = true
    /// The running push/pull cycle, if any. Concurrent `syncNow()` callers join it instead of starting another.
    private var syncTask: Task<Void, Never>?
    private var resyncRequested = false
    private var retryAttempt = 0
    private var retryTask: Task<Void, Never>?
    private var eventsTask: Task<Void, Never>?
    private var connectivityTask: Task<Void, Never>?
    private var started = false
    private var pendingPushToken: String?

    public init(
        store: LocalStore,
        remote: RemoteAPI,
        configuration: Configuration,
        time: TimeSource = SystemTime(),
        ids: IDGenerating = UUIDGenerator(),
        sleeper: Sleeping = TaskSleeper(),
        connectivity: ConnectivityMonitoring? = nil,
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.store = store
        self.remote = remote
        self.config = configuration
        self.time = time
        self.ids = ids
        self.sleeper = sleeper
        self.connectivity = connectivity
        self.jitter = jitter
    }

    // MARK: SyncControlling

    public nonisolated func statusUpdates() -> AsyncStream<SyncStatus> { statusCenter.stream() }

    #if canImport(Combine)
    public nonisolated var statusPublisher: AnyPublisher<SyncStatus, Never> { statusCenter.publisher }
    #endif

    // MARK: Lifecycle

    /// Begin reacting to connectivity and realtime events, and run an initial sync.
    public func start() async {
        guard !started else { return }
        started = true
        await refreshPendingCount()
        if let connectivity {
            connectivityTask = Task { [weak self] in
                for await online in connectivity.updates { await self?.connectivityChanged(online) }
            }
        }
        startEvents()
        requestSync()
    }

    public func stop() {
        started = false
        syncTask?.cancel()
        retryTask?.cancel()
        eventsTask?.cancel()
        connectivityTask?.cancel()
        retryTask = nil
        eventsTask = nil
        connectivityTask = nil
    }

    /// Remember the APNs token and register it with the server (retried on the next successful sync if it fails).
    public func registerPushToken(_ token: String) async {
        pendingPushToken = token
        await flushPushToken()
    }

    // MARK: Local writes

    /// Applies a local edit: stamps each changed field, commits record + outbox atomically, then nudges sync.
    /// No-op edits (value unchanged) produce no mutation, so autosave can call this freely.
    @discardableResult
    public func write(kind: EntityKind, id: String, projectID: String, changes: [String: FieldValue]) async throws -> Bool {
        let current = try await store.record(id: id)
        var stamped: [String: Stamped] = [:]
        for (name, value) in changes.sorted(by: { $0.key < $1.key }) where current?.fields[name]?.value != value {
            stamped[name] = Stamped(value: value, stamp: try await nextStamp(), prev: current?.fields[name]?.stamp)
        }
        guard !stamped.isEmpty else { return false }
        let patch = EntityRecord(id: id, kind: kind, projectID: projectID, fields: stamped)
        let mutation = Mutation(id: ids.newID(), recordID: id, kind: kind, projectID: projectID, fields: stamped, createdAt: time.now())
        try await store.apply(StoreBatch(upsertRecords: [patch], enqueue: [mutation], clockState: clock?.latest))
        await refreshPendingCount()
        requestSync()
        return true
    }

    /// Re-applies a value as a brand-new edit (used by "restore my version").
    public func rewrite(recordID: String, field: String, value: FieldValue) async throws {
        guard let record = try await store.record(id: recordID) else { return }
        // Force a write even if the current value happens to equal it by stamping unconditionally.
        let stamp = try await nextStamp()
        let fields = [field: Stamped(value: value, stamp: stamp, prev: record.fields[field]?.stamp)]
        let patch = EntityRecord(id: recordID, kind: record.kind, projectID: record.projectID, fields: fields)
        let mutation = Mutation(id: ids.newID(), recordID: recordID, kind: record.kind, projectID: record.projectID, fields: fields, createdAt: time.now())
        try await store.apply(StoreBatch(upsertRecords: [patch], enqueue: [mutation], clockState: clock?.latest))
        await refreshPendingCount()
        requestSync()
    }

    public func dismissConflict(id: String) async throws {
        try await store.apply(StoreBatch(dismissedConflicts: [id]))
    }

    /// Restores the persisted clock exactly once. The re-check after the `await` matters: actors are
    /// reentrant, so two concurrent first writes could otherwise both restore and the second would
    /// reset the clock the first had already advanced (producing duplicate stamps).
    private func ensureClock() async throws {
        guard clock == nil else { return }
        let restored = try await store.clockState()
        if clock == nil {
            clock = HLClock(node: config.deviceID, restoring: restored)
        }
    }

    private func nextStamp() async throws -> HLC {
        try await ensureClock()
        return clock!.tick(physicalMillis: time.nowMillis())
    }

    // MARK: Sync cycle

    /// Runs a push/pull cycle and returns when it has finished. If a cycle is already running, this joins it
    /// (and asks it to go around once more so changes made since it started are included), so callers such as
    /// pull-to-refresh or a background-task handler never report "done" while work is still in flight.
    /// Cancelling the caller cancels the cycle; that is safe because the outbox is transactional.
    public func syncNow() async {
        guard isOnline else {
            statusCenter.update { $0.state = .offline }
            await refreshPendingCount()
            return
        }
        if let running = syncTask {
            resyncRequested = true
            await running.value
            return
        }
        retryTask?.cancel() // a manual or event-driven sync supersedes a pending backoff
        retryTask = nil
        let task = Task { await self.runSyncCycles() }
        syncTask = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func runSyncCycles() async {
        defer { syncTask = nil }
        repeat {
            resyncRequested = false
            statusCenter.update { $0.state = .syncing }
            do {
                try await pushPending()
                try await pullAll()
                retryAttempt = 0
                await flushPushToken()
                let pending = (try? await store.pendingMutations().count) ?? 0
                let now = time.now()
                statusCenter.update {
                    $0.state = .idle
                    $0.pendingChanges = pending
                    $0.lastSyncedAt = now
                }
            } catch let error as RemoteError where error.isTransient {
                await refreshPendingCount()
                scheduleRetry(isOffline: error == .offline)
                break
            } catch is CancellationError {
                await refreshPendingCount()
                break
            } catch {
                await refreshPendingCount()
                statusCenter.update { $0.state = .failed(message: Self.describe(error)) }
                break
            }
        } while resyncRequested && !Task.isCancelled
    }

    private func requestSync() {
        if syncTask != nil {
            resyncRequested = true
        } else {
            Task { await self.syncNow() }
        }
    }

    private func pushPending() async throws {
        while true {
            let queue = try await store.pendingMutations()
            guard !queue.isEmpty else { return }
            let groups = OutboxCoalescer.coalesce(Array(queue.prefix(config.pushBatchSize)))
            let response = try await remote.push(deviceID: config.deviceID, mutations: groups.map(\.wire))

            let accepted = Set(response.accepted)
            // Permanently rejected mutations (e.g. we were removed from the project) are dropped, not retried forever.
            let rejected = Set(response.rejected.compactMap(\.id))
            var completed = Set<String>()
            for group in groups where accepted.contains(group.wire.id) || rejected.contains(group.wire.id) {
                completed.formUnion(group.sourceIDs)
            }
            guard !completed.isEmpty else { throw RemoteError.invalidResponse }
            try await store.apply(StoreBatch(dequeue: completed))
            await refreshPendingCount()
        }
    }

    private func pullAll() async throws {
        while true {
            let since = try await store.cursor()
            let page = try await remote.pull(since: since, limit: config.pullPageSize)
            try await applyRemote(page)
            if !page.hasMore { return }
        }
    }

    private func applyRemote(_ page: PullResponse) async throws {
        guard !page.records.isEmpty else {
            try await store.apply(StoreBatch(cursor: page.cursor))
            return
        }
        try await ensureClock() // observe() needs the restored clock, not a fresh one

        var conflicts: [ConflictRecord] = []
        let now = time.now()
        for incoming in page.records {
            for stamped in incoming.fields.values {
                clock?.observe(stamped.stamp, physicalMillis: time.nowMillis())
            }
            // Detection reads the local record as it is *before* this page is merged in.
            let local = try await store.record(id: incoming.id)
            conflicts += ConflictDetector.detect(local: local, incoming: incoming, deviceID: config.deviceID, ignoring: Self.silentFields, detectedAt: now)
        }
        try await store.apply(StoreBatch(upsertRecords: page.records, cursor: page.cursor, conflicts: conflicts, clockState: clock?.latest))
    }

    // MARK: Retry, connectivity, realtime

    private func scheduleRetry(isOffline: Bool) {
        retryAttempt += 1
        guard config.retry.shouldRetry(attempt: retryAttempt) else {
            statusCenter.update { $0.state = .failed(message: "Couldn't reach the server. Pull to retry.") }
            return
        }
        let delay = config.retry.delay(forAttempt: retryAttempt, jitter: jitter())
        let next = time.now().addingTimeInterval(delay.timeInterval)
        let attempt = retryAttempt
        statusCenter.update { $0.state = isOffline ? .offline : .retrying(attempt: attempt, nextAttemptAt: next) }
        let sleeper = self.sleeper
        retryTask = Task { [weak self] in
            try? await sleeper.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.retryFired()
        }
    }

    /// Clears the handle *before* syncing: `syncNow()` cancels any pending retry, and this task must not cancel itself.
    private func retryFired() async {
        retryTask = nil
        await syncNow()
    }

    private func connectivityChanged(_ online: Bool) {
        guard online != isOnline else { return }
        isOnline = online
        if online {
            retryAttempt = 0
            retryTask?.cancel()
            startEvents()
            requestSync()
        } else {
            eventsTask?.cancel()
            retryTask?.cancel()
            statusCenter.update { $0.state = .offline }
        }
    }

    /// Keeps a realtime channel open while online. Events are hints that trigger a pull, never data.
    private func startEvents() {
        eventsTask?.cancel()
        guard isOnline else { return }
        let remote = self.remote
        let deviceID = config.deviceID
        let retry = config.retry
        let sleeper = self.sleeper
        let jitter = self.jitter
        eventsTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                do {
                    for try await _ in remote.events(deviceID: deviceID) {
                        attempt = 0
                        await self?.syncNow()
                    }
                } catch {
                    // fall through to reconnect
                }
                attempt += 1
                let delay = retry.delay(forAttempt: attempt, jitter: jitter())
                try? await sleeper.sleep(for: delay)
            }
        }
    }

    private func flushPushToken() async {
        guard let token = pendingPushToken else { return }
        do {
            try await remote.registerDevice(deviceID: config.deviceID, apnsToken: token)
            pendingPushToken = nil
        } catch {
            // Keep it; the next successful sync tries again.
        }
    }

    private func refreshPendingCount() async {
        let count = (try? await store.pendingMutations().count) ?? 0
        statusCenter.update { $0.pendingChanges = count }
    }

    private static func describe(_ error: Error) -> String {
        switch error as? RemoteError {
        case .unauthorized: "Your session expired. Please sign in again."
        case .server(_, let code?): "The server rejected the request (\(code))."
        default: "Sync failed. Your changes are safe on this device."
        }
    }
}
