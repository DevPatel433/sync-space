import Foundation
import Networking
import SwiftUI
import SyncCore

/// Top-level state machine: launching → (signed out | ready | failed).
@MainActor
final class RootModel: ObservableObject {
    enum State {
        case launching
        case signedOut
        case ready(AppCoordinator)
        case failed(String)
    }

    @Published private(set) var state: State = .launching

    private let mode: LaunchMode
    private let sessions: SessionStoring
    private let deviceID: String
    private var services: AppServices?
    private var pendingURL: URL?

    init(mode: LaunchMode = .current(), sessions: SessionStoring = KeychainSessionStore(), defaults: UserDefaults = .standard) {
        self.mode = mode
        self.sessions = sessions
        // One stable id per install. It is also the node id inside every HLC stamp this device writes.
        if let existing = defaults.string(forKey: "syncspace.deviceID") {
            self.deviceID = existing
        } else {
            let fresh = UUID().uuidString.lowercased()
            defaults.set(fresh, forKey: "syncspace.deviceID")
            self.deviceID = fresh
        }
    }

    func start() async {
        guard case .launching = state else { return }
        do {
            switch mode {
            case .live(let baseURL):
                if let session = sessions.load() {
                    try await activate(ServiceFactory.live(session: session, baseURL: baseURL, sessions: sessions, deviceID: deviceID))
                } else {
                    state = .signedOut
                }
            case .demo:
                try await activate(ServiceFactory.simulated(seedData: true, deviceID: deviceID))
            case .uiTesting:
                try await activate(ServiceFactory.simulated(seedData: false, deviceID: deviceID))
            }
        } catch {
            state = .failed("The local database couldn't be opened. \(error.localizedDescription)")
        }
    }

    func signIn(name: String) async throws {
        guard case .live(let baseURL) = mode else { return }
        let session = try await AuthClient(baseURL: baseURL).signIn(name: name)
        try sessions.save(session)
        try await activate(ServiceFactory.live(session: session, baseURL: baseURL, sessions: sessions, deviceID: deviceID))
    }

    func retry() async {
        state = .launching
        await start()
    }

    func signOut() {
        let engine = services?.engine // capture now: `services` is cleared below, before the Task runs
        Task { await engine?.stop() }
        PushCoordinator.shared.reset()
        services = nil
        sessions.clear()
        // The per-user database stays on disk so unsynced edits survive and signing back in resumes.
        state = mode.isLive ? .signedOut : .launching
        if !mode.isLive { Task { await start() } }
    }

    func handle(url: URL) {
        if case .ready(let coordinator) = state { coordinator.handle(url: url) } else { pendingURL = url }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background: BackgroundSyncScheduler.schedule()
        case .active: if let engine = services?.engine { Task { await engine.syncNow() } }
        default: break
        }
    }

    // MARK: Activation

    private func activate(_ services: AppServices) async {
        self.services = services
        let coordinator = AppCoordinator(services: services, signOut: { [weak self] in self?.signOut() })

        let engine = services.engine
        PushCoordinator.shared.configure(
            sync: { await engine.syncNow() },
            registerToken: { token in await engine.registerPushToken(token) },
            openTask: { [weak coordinator] projectID, taskID in coordinator?.open(projectID: projectID, taskID: taskID) }
        )

        await engine.start()
        state = .ready(coordinator)
        if let url = pendingURL { pendingURL = nil; coordinator.handle(url: url) }
    }
}
