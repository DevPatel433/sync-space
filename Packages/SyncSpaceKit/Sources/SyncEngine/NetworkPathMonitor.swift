import Foundation
import SyncCore
#if canImport(Network)
import Network

/// `ConnectivityMonitoring` backed by `NWPathMonitor`. Emits the current state first, then every change.
public final class NetworkPathMonitor: ConnectivityMonitoring, @unchecked Sendable {
    private let multicast = Multicast<Bool>()
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "syncspace.network-path")
    private let lock = NSLock()
    private var latest = true

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let online = path.status == .satisfied
            self.lock.lock()
            self.latest = online
            self.lock.unlock()
            self.multicast.send(online)
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    public var updates: AsyncStream<Bool> {
        lock.lock(); defer { lock.unlock() }
        return multicast.stream(initial: latest)
    }
}
#endif
