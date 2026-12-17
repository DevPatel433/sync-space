import Foundation
import SyncCore
import SyncTesting
import XCTest
@testable import SyncEngine

/// One simulated phone: its own database, clock and network switch, talking to a shared in-process server.
struct Device {
    let id: String
    let userID: String
    let store: InMemoryStore
    let engine: SyncEngine
    let network: NetworkSwitch
    let failures: FailureInjector
    let remote: LoopbackRemote
    let time: ManualTime
    let sleeper: RecordingSleeper
    let projects: DefaultProjectRepository
    let tasks: DefaultTaskRepository
    let conflicts: DefaultConflictRepository

    func sync() async { await engine.syncNow() }
    func pendingCount() async -> Int { (try? await store.pendingMutations().count) ?? -1 }
    func conflictList() async -> [ConflictRecord] { (try? await store.conflicts()) ?? [] }

    func task(_ id: String) async -> TaskItem? {
        guard let record = try? await store.record(id: id) else { return nil }
        return TaskItem(record: record)
    }

    func status() async -> SyncStatus {
        var iterator = engine.statusUpdates().makeAsyncIterator()
        return await iterator.next() ?? SyncStatus()
    }
}

enum Harness {
    static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    static func server() -> InMemoryServer {
        InMemoryServer(users: [Member(id: "alice", name: "Alice"), Member(id: "bob", name: "Bob")])
    }

    /// - Parameters:
    ///   - sleeper: defaults to one that never returns, so retries happen only when a test calls `sync()`.
    ///     Pass `RecordingSleeper()` to let backoff fire on its own.
    static func device(
        _ id: String,
        user: String = "alice",
        server: InMemoryServer,
        store: InMemoryStore = InMemoryStore(),
        time: ManualTime = ManualTime(epoch),
        online: Bool = true,
        observeConnectivity: Bool = false,
        sleeper: RecordingSleeper = RecordingSleeper(suspends: true),
        retry: RetryPolicy = RetryPolicy(base: .milliseconds(10), cap: .milliseconds(40)),
        pushBatchSize: Int = 100,
        pullPageSize: Int = 500
    ) -> Device {
        let network = NetworkSwitch(online: online)
        let failures = FailureInjector()
        let remote = LoopbackRemote(server: server, userID: user, network: network, failures: failures)
        let engine = SyncEngine(
            store: store,
            remote: remote,
            configuration: .init(deviceID: id, pushBatchSize: pushBatchSize, pullPageSize: pullPageSize, retry: retry),
            time: time,
            ids: SequentialIDs(prefix: "\(id)-mut"),
            sleeper: sleeper,
            connectivity: observeConnectivity ? network : nil,
            jitter: { 1 } // full delay, so expected backoff values are exact
        )
        let repoIDs = SequentialIDs(prefix: "\(id)-rec")
        return Device(
            id: id, userID: user, store: store, engine: engine, network: network, failures: failures, remote: remote,
            time: time, sleeper: sleeper,
            projects: DefaultProjectRepository(store: store, engine: engine, remote: remote, ids: repoIDs),
            tasks: DefaultTaskRepository(store: store, engine: engine, ids: repoIDs),
            conflicts: DefaultConflictRepository(store: store, engine: engine)
        )
    }

    struct Shared {
        let server: InMemoryServer
        let a: Device
        let b: Device
        let projectID: String
        let taskID: String
    }

    /// Alice (device A) creates a project with one task and syncs; Bob (device B) is invited and syncs.
    /// Both devices end up holding the same base state, which is the starting point for every conflict scenario.
    static func sharedFixture(timeA: ManualTime = ManualTime(epoch), timeB: ManualTime = ManualTime(epoch)) async throws -> Shared {
        let server = server()
        let a = device("A", user: "alice", server: server, time: timeA)
        let b = device("B", user: "bob", server: server, time: timeB)
        let project = try await a.projects.createProject(name: "Shared", colorHex: "#4F6BED")
        let task = try await a.tasks.createTask(projectID: project.id, title: "Base", status: .todo)
        await a.sync()
        try await a.projects.addMember(projectID: project.id, userID: "bob")
        await b.sync()
        return Shared(server: server, a: a, b: b, projectID: project.id, taskID: task.id)
    }
}

// MARK: - Waiting helpers (poll with a deadline instead of sleeping for a guess)

func waitUntil(timeout: Duration = .seconds(5), _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

func waitForStatus(of device: Device, timeout: Duration = .seconds(5), where predicate: @escaping @Sendable (SyncStatus) -> Bool) async -> Bool {
    let stream = device.engine.statusUpdates()
    return await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await status in stream where predicate(status) { return true }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
    }
}

func firstValue<T: Sendable>(of stream: AsyncStream<T>, timeout: Duration = .seconds(5), where predicate: @escaping @Sendable (T) -> Bool) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask {
            for await value in stream where predicate(value) { return value }
            return nil
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let result = (await group.next()) ?? nil
        group.cancelAll()
        return result
    }
}
