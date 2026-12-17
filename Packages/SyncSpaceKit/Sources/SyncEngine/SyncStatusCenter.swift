import Foundation
import SyncCore
#if canImport(Combine)
import Combine
#endif

/// Holds the latest `SyncStatus` and exposes it both as `AsyncStream` (Swift Concurrency) and as a
/// Combine publisher. This is the bridge between the engine actor and UI code that composes with Combine.
public final class SyncStatusCenter: @unchecked Sendable {
    private let lock = NSLock()
    private var status = SyncStatus()
    private let multicast = Multicast<SyncStatus>()
    #if canImport(Combine)
    private let subject = CurrentValueSubject<SyncStatus, Never>(SyncStatus())
    public var publisher: AnyPublisher<SyncStatus, Never> {
        subject.removeDuplicates().eraseToAnyPublisher()
    }
    #endif

    public init() {}

    public var current: SyncStatus {
        lock.lock(); defer { lock.unlock() }
        return status
    }

    public func update(_ transform: (inout SyncStatus) -> Void) {
        lock.lock()
        var next = status
        transform(&next)
        let changed = next != status
        status = next
        lock.unlock()
        guard changed else { return }
        multicast.send(next)
        #if canImport(Combine)
        subject.send(next)
        #endif
    }

    public func stream() -> AsyncStream<SyncStatus> {
        multicast.stream(initial: current)
    }
}
