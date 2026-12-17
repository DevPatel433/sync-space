import SyncCore
import SyncTesting
import XCTest
@testable import SyncEngine

/// End-to-end sync behaviour: real engine, real repositories, in-memory store, in-process server.
final class SyncEngineScenarioTests: XCTestCase {
    // MARK: Offline first

    func testEditsMadeOfflineAreVisibleImmediatelyAndQueuedNotLost() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, online: false)

        let project = try await a.projects.createProject(name: "Offline", colorHex: "#4F6BED")
        let task = try await a.tasks.createTask(projectID: project.id, title: "Written on a plane", status: .todo)
        await a.sync()

        let local = await a.task(task.id)
        let pending = await a.pendingCount()
        let seq = await server.currentSeq
        let status = await a.status()
        XCTAssertEqual(local?.title, "Written on a plane", "the edit must be readable straight away")
        XCTAssertEqual(pending, 2, "project + task are waiting in the outbox")
        XCTAssertEqual(seq, 0, "nothing has reached the server")
        XCTAssertEqual(status.state, .offline)
        XCTAssertEqual(status.pendingChanges, 2)
    }

    func testReconnectingDrainsTheOutboxAndTheServerHasTheData() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, online: false)
        let project = try await a.projects.createProject(name: "Offline", colorHex: "#4F6BED")
        let task = try await a.tasks.createTask(projectID: project.id, title: "Queued", status: .todo)
        await a.sync()

        a.network.setOnline(true)
        await a.sync()

        let pending = await a.pendingCount()
        let remoteTask = await server.record(id: task.id)
        let status = await a.status()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(remoteTask?[Field.title]?.stringValue, "Queued")
        XCTAssertEqual(status.state, .idle)
        XCTAssertNotNil(status.lastSyncedAt)
    }

    func testManyOfflineEditsToOneRecordAreSentAsASinglePatch() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server)
        let project = try await a.projects.createProject(name: "P", colorHex: "#4F6BED")
        let task = try await a.tasks.createTask(projectID: project.id, title: "v0", status: .todo)
        await a.sync()
        let baseline = await server.receivedMutationCount

        a.network.setOnline(false)
        for i in 1...5 { try await a.tasks.update(taskID: task.id, edit: TaskEdit(title: "v\(i)")) }
        a.network.setOnline(true)
        await a.sync()

        let received = await server.receivedMutationCount
        let remote = await server.record(id: task.id)
        XCTAssertEqual(received - baseline, 1, "five edits to one record coalesce into one wire mutation")
        XCTAssertEqual(remote?[Field.title]?.stringValue, "v5")
    }

    func testBatchingAndPagingStillTransferEverything() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, online: false, pushBatchSize: 2)
        let project = try await a.projects.createProject(name: "Big", colorHex: "#4F6BED")
        for i in 0..<6 { try await a.tasks.createTask(projectID: project.id, title: "T\(i)", status: .todo) }
        a.network.setOnline(true)
        await a.sync()
        try await a.projects.addMember(projectID: project.id, userID: "bob")

        let b = Harness.device("B", user: "bob", server: server, pullPageSize: 3)
        await b.sync()

        let tasks = try await b.store.records(kind: .task, projectID: project.id)
        let pending = await a.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(tasks.count, 6, "a pull of 7 records in pages of 3 must follow `hasMore` to the end")
    }

    // MARK: Two devices

    func testTwoDevicesConverge() async throws {
        let f = try await Harness.sharedFixture()
        let seen = await f.b.task(f.taskID)
        XCTAssertEqual(seen?.title, "Base")

        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "Edited on B"))
        await f.b.sync()
        await f.a.sync()

        let onA = await f.a.task(f.taskID)
        XCTAssertEqual(onA?.title, "Edited on B")
        let conflicts = await f.a.conflictList()
        XCTAssertTrue(conflicts.isEmpty, "a sequential edit is an update, not a conflict")
    }

    func testRealtimeEventsPullChangesWithoutAManualSync() async throws {
        let f = try await Harness.sharedFixture()
        await f.b.engine.start()
        defer { Task { await f.b.engine.stop() } }

        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "Live"))

        let arrived = await waitUntil { await f.b.task(f.taskID)?.title == "Live" }
        XCTAssertTrue(arrived, "device B should receive the change through the realtime channel")
    }

    // MARK: Conflicts

    func testEditsToDifferentFieldsOfTheSameTaskBothSurviveAndAreNotConflicts() async throws {
        let f = try await Harness.sharedFixture()
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)

        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(notes: "Notes from A"))
        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(priority: .high))

        f.a.network.setOnline(true); await f.a.sync()
        f.b.network.setOnline(true); await f.b.sync()
        await f.a.sync()

        let onA = await f.a.task(f.taskID)
        let onB = await f.b.task(f.taskID)
        XCTAssertEqual(onA?.notes, "Notes from A")
        XCTAssertEqual(onA?.priority, .high)
        XCTAssertEqual(onA, onB)
        let conflictsA = await f.a.conflictList()
        let conflictsB = await f.b.conflictList()
        XCTAssertTrue(conflictsA.isEmpty && conflictsB.isEmpty)
    }

    func testConcurrentEditsToTheSameFieldNewestWinsEverywhereAndTheLoserIsToldAboutIt() async throws {
        // B's clock is 10 s ahead, so B's edit is the newer one regardless of who syncs first.
        let f = try await Harness.sharedFixture(timeA: ManualTime(Harness.epoch), timeB: ManualTime(Harness.epoch.addingTimeInterval(10)))
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)
        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "A title"))
        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "B title"))

        f.a.network.setOnline(true); await f.a.sync()
        f.b.network.setOnline(true); await f.b.sync()
        await f.a.sync()

        let onA = await f.a.task(f.taskID)
        let onB = await f.b.task(f.taskID)
        XCTAssertEqual(onA?.title, "B title")
        XCTAssertEqual(onB?.title, "B title", "both devices agree on the newest edit")

        let conflictsA = await f.a.conflictList()
        XCTAssertEqual(conflictsA.count, 1)
        let conflict = try XCTUnwrap(conflictsA.first)
        XCTAssertEqual(conflict.field, Field.title)
        XCTAssertEqual(conflict.localValue, .string("A title"))
        XCTAssertEqual(conflict.remoteValue, .string("B title"))
        XCTAssertEqual(conflict.recordID, f.taskID)
        let conflictsB = await f.b.conflictList()
        XCTAssertTrue(conflictsB.isEmpty, "B's edit won, so nothing of B's was replaced")
    }

    func testTheLosingEditIsReportedWhicheverDeviceSyncsFirst() async throws {
        let f = try await Harness.sharedFixture(timeA: ManualTime(Harness.epoch), timeB: ManualTime(Harness.epoch.addingTimeInterval(10)))
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)
        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "A title"))
        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "B title"))

        // This time the *newer* edit (B) reaches the server first; A's older push then loses on arrival.
        f.b.network.setOnline(true); await f.b.sync()
        f.a.network.setOnline(true); await f.a.sync()

        let onA = await f.a.task(f.taskID)
        let conflictsA = await f.a.conflictList()
        XCTAssertEqual(onA?.title, "B title")
        XCTAssertEqual(conflictsA.count, 1, "detection must not depend on the order the pushes arrive in")
    }

    func testRestoringMyVersionWinsEverywhereAndDoesNotBounceBackAsAnotherConflict() async throws {
        let f = try await Harness.sharedFixture(timeA: ManualTime(Harness.epoch), timeB: ManualTime(Harness.epoch.addingTimeInterval(10)))
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)
        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "A title"))
        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "B title"))
        f.a.network.setOnline(true); await f.a.sync()
        f.b.network.setOnline(true); await f.b.sync()
        await f.a.sync()

        let listed = await f.a.conflictList()
        let conflict = try XCTUnwrap(listed.first)
        try await f.a.conflicts.restoreLocalValue(conflictID: conflict.id)
        await f.a.sync()
        await f.b.sync()

        let onA = await f.a.task(f.taskID)
        let onB = await f.b.task(f.taskID)
        XCTAssertEqual(onA?.title, "A title")
        XCTAssertEqual(onB?.title, "A title", "restoring is a fresh edit, so it wins on every device")
        let conflictsA = await f.a.conflictList()
        let conflictsB = await f.b.conflictList()
        XCTAssertTrue(conflictsA.isEmpty, "the notice is cleared once acted on")
        XCTAssertTrue(conflictsB.isEmpty, "B must see an ordinary update: A had seen B's value when restoring over it")
    }

    func testDismissingAConflictKeepsTheMergedValue() async throws {
        let f = try await Harness.sharedFixture(timeA: ManualTime(Harness.epoch), timeB: ManualTime(Harness.epoch.addingTimeInterval(10)))
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)
        try await f.a.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "A title"))
        try await f.b.tasks.update(taskID: f.taskID, edit: TaskEdit(title: "B title"))
        f.a.network.setOnline(true); await f.a.sync()
        f.b.network.setOnline(true); await f.b.sync()
        await f.a.sync()

        let listed = await f.a.conflictList()
        let conflict = try XCTUnwrap(listed.first)
        try await f.a.conflicts.dismiss(conflictID: conflict.id)

        let remaining = await f.a.conflictList()
        let onA = await f.a.task(f.taskID)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(onA?.title, "B title")
    }

    func testMovingTheSameCardToDifferentColumnsConvergesToOneAnswer() async throws {
        let f = try await Harness.sharedFixture(timeA: ManualTime(Harness.epoch), timeB: ManualTime(Harness.epoch.addingTimeInterval(10)))
        f.a.network.setOnline(false)
        f.b.network.setOnline(false)
        try await f.a.tasks.move(taskID: f.taskID, to: .doing, atIndex: 0)
        try await f.b.tasks.move(taskID: f.taskID, to: .done, atIndex: 0)
        f.a.network.setOnline(true); await f.a.sync()
        f.b.network.setOnline(true); await f.b.sync()
        await f.a.sync()

        let onA = await f.a.task(f.taskID)
        let onB = await f.b.task(f.taskID)
        XCTAssertEqual(onA?.status, .done)
        XCTAssertEqual(onA?.status, onB?.status)
        XCTAssertEqual(onA?.position, onB?.position, "status and position are written together but merge per field; they must still agree")
    }

    // MARK: Failure handling

    func testAPushWhoseResponseWasLostIsHarmlessToRepeat() async throws {
        let server = Harness.server()
        // An instant sleeper lets the engine's own retry fire, so there is no test-driven sync to race against.
        let a = Harness.device("A", server: server, sleeper: RecordingSleeper())
        a.failures.loseNextPushResponses(1) // armed before the write that triggers the first sync

        _ = try await a.projects.createProject(name: "P", colorHex: "#4F6BED")
        let settled = await waitForStatus(of: a) { $0.state == .idle && $0.pendingChanges == 0 && $0.lastSyncedAt != nil }
        XCTAssertTrue(settled)

        let seq = await server.currentSeq
        let received = await server.receivedMutationCount
        XCTAssertEqual(received, 2, "the first send was applied but unacknowledged, so the same mutation was sent again")
        XCTAssertEqual(seq, 1, "the server recognised the duplicate by id and changed nothing the second time")
    }

    func testTransientFailuresRetryWithExponentialBackoffUntilSuccess() async throws {
        let server = Harness.server()
        let sleeper = RecordingSleeper() // returns after ~1 ms so retries actually fire
        let a = Harness.device("A", server: server, sleeper: sleeper, retry: RetryPolicy(base: .milliseconds(10), cap: .milliseconds(40)))
        a.failures.failNext(4)

        _ = try await a.projects.createProject(name: "P", colorHex: "#4F6BED")
        let recovered = await waitForStatus(of: a) { $0.state == .idle && $0.pendingChanges == 0 && $0.lastSyncedAt != nil }
        XCTAssertTrue(recovered, "the engine should keep retrying until the server answers")

        let millis = sleeper.durations.map { Double($0.components.seconds) * 1000 + Double($0.components.attoseconds) / 1e15 }
        XCTAssertEqual(millis.count, 4)
        for (actual, expected) in zip(millis, [10.0, 20.0, 40.0, 40.0]) { XCTAssertEqual(actual, expected, accuracy: 0.01) }
        let onServer = await server.currentSeq
        XCTAssertEqual(onServer, 1)
    }

    func testAPermanentRejectionDropsTheMutationInsteadOfRetryingForever() async throws {
        let server = Harness.server()
        let alice = Harness.device("A", user: "alice", server: server)
        let project = try await alice.projects.createProject(name: "Private", colorHex: "#4F6BED")
        await alice.sync()

        let bob = Harness.device("B", user: "bob", server: server) // not a member
        try await bob.engine.write(kind: .task, id: "intruder", projectID: project.id, changes: [Field.title: .string("x"), Field.position: .string("V")])
        await bob.sync()

        let pending = await bob.pendingCount()
        let record = await server.record(id: "intruder")
        let status = await bob.status()
        XCTAssertEqual(pending, 0, "a forbidden mutation can never succeed, so it must leave the queue")
        XCTAssertNil(record)
        XCTAssertEqual(status.state, .idle)
        XCTAssertTrue(bob.sleeper.durations.isEmpty, "and it must not schedule a retry")
    }

    func testAnExpiredSessionStopsTheEngineInsteadOfHammeringTheServer() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server)
        a.failures.failNext(100, with: .unauthorized) // every attempt, so no interleaving can succeed

        _ = try await a.projects.createProject(name: "P", colorHex: "#4F6BED")
        await a.sync()

        let status = await a.status()
        let pending = await a.pendingCount()
        guard case .failed = status.state else { return XCTFail("expected .failed, got \(status.state)") }
        XCTAssertEqual(pending, 1, "the change is still safe on the device")
        XCTAssertTrue(a.sleeper.durations.isEmpty, "401 is not transient, so no backoff retry")
    }

    // MARK: Connectivity

    func testConnectivityChangesDriveSyncWithoutManualCalls() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, observeConnectivity: true)
        await a.engine.start()
        defer { Task { await a.engine.stop() } }

        a.network.setOnline(false)
        let wentOffline = await waitForStatus(of: a) { $0.state == .offline }
        XCTAssertTrue(wentOffline)

        let project = try await a.projects.createProject(name: "While offline", colorHex: "#4F6BED")
        let notYet = await server.record(id: project.id)
        XCTAssertNil(notYet)

        a.network.setOnline(true)
        let arrived = await waitUntil { await server.record(id: project.id) != nil }
        XCTAssertTrue(arrived, "coming back online must flush the outbox on its own")
    }

    // MARK: Persistence of the clock

    func testStampsStayMonotonicAcrossARestartEvenIfTheDeviceClockWasSetBack() async throws {
        let server = Harness.server()
        let store = InMemoryStore()
        let first = Harness.device("A", server: server, store: store, time: ManualTime(Harness.epoch), online: false)
        try await first.engine.write(kind: .project, id: "p", projectID: "p", changes: [Field.name: .string("x")])
        let firstRecord = try await store.record(id: "p")
        let before = try XCTUnwrap(firstRecord?.fields[Field.name]?.stamp)

        // "Relaunch": same database, new engine, device clock an hour earlier.
        let second = Harness.device("A", server: server, store: store, time: ManualTime(Harness.epoch.addingTimeInterval(-3600)), online: false)
        try await second.engine.write(kind: .project, id: "p", projectID: "p", changes: [Field.name: .string("y")])
        let secondRecord = try await store.record(id: "p")
        let after = try XCTUnwrap(secondRecord?.fields[Field.name]?.stamp)

        XCTAssertGreaterThan(after, before, "otherwise the newer edit would lose to the older one")
        XCTAssertEqual(secondRecord?[Field.name]?.stringValue, "y")
    }

    // MARK: Push token

    func testPushTokenIsRegisteredAndRetainedUntilTheServerIsReachable() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, online: false)

        await a.engine.registerPushToken("apns-token")
        XCTAssertNil(a.remote.registeredTokens["A"], "offline: not registered yet")

        a.network.setOnline(true)
        await a.sync()
        XCTAssertEqual(a.remote.registeredTokens["A"], "apns-token", "the next successful sync registers it")
    }

    // MARK: Status

    func testStatusReportsTheNumberOfPendingChanges() async throws {
        let server = Harness.server()
        let a = Harness.device("A", server: server, online: false)
        _ = try await a.projects.createProject(name: "P", colorHex: "#4F6BED")
        await a.sync()
        let status = await a.status()
        XCTAssertEqual(status.pendingChanges, 1)
        XCTAssertFalse(status.isFullySynced)
    }
}
