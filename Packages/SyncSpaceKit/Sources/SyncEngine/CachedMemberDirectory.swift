import Foundation
import SyncCore

/// `MemberDirectory` backed by the remote API with a small persisted cache, so assignee names
/// still resolve on a cold launch with no connection.
public actor CachedMemberDirectory: MemberDirectory {
    private let remote: RemoteAPI
    private let defaults: UserDefaults
    private let cacheKey: String
    private var cached: [Member]
    private var lastRefresh: Date?
    private let refreshInterval: TimeInterval
    private let time: TimeSource

    public init(remote: RemoteAPI, defaults: UserDefaults = .standard, cacheKey: String = "syncspace.members", refreshInterval: TimeInterval = 60, time: TimeSource = SystemTime()) {
        self.remote = remote
        self.defaults = defaults
        self.cacheKey = cacheKey
        self.refreshInterval = refreshInterval
        self.time = time
        if let data = defaults.data(forKey: cacheKey), let members = try? JSONDecoder().decode([Member].self, from: data) {
            self.cached = members
        } else {
            self.cached = []
        }
    }

    public func members() async -> [Member] {
        let now = time.now()
        if let lastRefresh, now.timeIntervalSince(lastRefresh) < refreshInterval, !cached.isEmpty { return cached }
        do {
            let fresh = try await remote.members()
            cached = fresh.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            lastRefresh = now
            if let data = try? JSONEncoder().encode(cached) { defaults.set(data, forKey: cacheKey) }
        } catch {
            // Offline or server trouble: keep serving what we know.
        }
        return cached
    }
}
