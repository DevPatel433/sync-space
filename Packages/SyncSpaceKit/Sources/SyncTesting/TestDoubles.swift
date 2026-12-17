import Foundation
import SyncCore

/// A clock you move by hand.
public final class ManualTime: TimeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    public init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    public func now() -> Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func advance(by seconds: TimeInterval) {
        lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock()
    }

    public func set(_ date: Date) {
        lock.lock(); current = date; lock.unlock()
    }
}

/// Predictable ids: `prefix-1`, `prefix-2`, …
public final class SequentialIDs: IDGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private var counter = 0
    private let prefix: String

    public init(prefix: String = "id") { self.prefix = prefix }

    public func newID() -> String {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        return "\(prefix)-\(counter)"
    }
}

/// Records what it was asked to wait for, so backoff is testable without waiting.
/// - `suspends == false` (default): returns after ~1 ms, so retries fire promptly.
/// - `suspends == true`: never returns on its own (until cancelled), so tests control exactly when a retry happens.
public final class RecordingSleeper: Sleeping, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Duration] = []
    private let suspends: Bool

    public init(suspends: Bool = false) { self.suspends = suspends }

    public var durations: [Duration] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    public func sleep(for duration: Duration) async throws {
        lock.lock(); recorded.append(duration); lock.unlock()
        try await Task.sleep(for: suspends ? .seconds(3600) : .milliseconds(1))
    }
}

/// A network you can cut. Doubles as the `ConnectivityMonitoring` the engine observes.
public final class NetworkSwitch: ConnectivityMonitoring, @unchecked Sendable {
    private let lock = NSLock()
    private var online: Bool
    private let multicast = Multicast<Bool>()

    public init(online: Bool = true) { self.online = online }

    public var isOnline: Bool {
        lock.lock(); defer { lock.unlock() }
        return online
    }

    public func setOnline(_ value: Bool) {
        lock.lock(); online = value; lock.unlock()
        multicast.send(value)
    }

    public var updates: AsyncStream<Bool> { multicast.stream(initial: isOnline) }
}

/// Fails the next N remote calls with a given error (to exercise retry/backoff paths).
public final class FailureInjector: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0
    private var lostResponses = 0
    private var error: RemoteError = .server(status: 503, code: nil)

    public init() {}

    /// The next `count` pushes are applied by the server but the client never receives the response
    /// (the classic "did my request go through?" failure). Exercises idempotent retry.
    public func loseNextPushResponses(_ count: Int) {
        lock.lock(); lostResponses = count; lock.unlock()
    }

    func responseCheckpoint() throws {
        lock.lock()
        defer { lock.unlock() }
        if lostResponses > 0 {
            lostResponses -= 1
            throw RemoteError.offline
        }
    }

    public func failNext(_ count: Int, with error: RemoteError = .server(status: 503, code: nil)) {
        lock.lock(); remaining = count; self.error = error; lock.unlock()
    }

    func checkpoint() throws {
        lock.lock()
        defer { lock.unlock() }
        if remaining > 0 {
            remaining -= 1
            throw error
        }
    }
}
