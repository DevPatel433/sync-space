import Foundation
import Networking
import Persistence
import SyncCore
import SyncEngine
import SyncTesting

/// Everything the UI layer needs, as protocols. Built once per signed-in session.
struct AppServices {
    let session: Session
    let engine: SyncEngine
    let projects: ProjectRepository
    let tasks: TaskRepository
    let conflicts: ConflictRepository
    let directory: MemberDirectory
    /// Only present in simulated modes.
    let demo: DemoControls?
}

/// The composition root. This is the *only* file that names concrete infrastructure types
/// (SwiftData store, URLSession client, loopback server); everything it returns is a protocol.
@MainActor
enum ServiceFactory {
    static func live(session: Session, baseURL: URL, sessions: SessionStoring, deviceID: String) throws -> AppServices {
        let store = try PersistenceFactory.makeStore(userID: session.userID)
        let remote = RESTRemoteAPI(baseURL: baseURL, tokens: sessions)
        return assemble(session: session, store: store, remote: remote, deviceID: deviceID, connectivity: NetworkPathMonitor())
    }

    /// Demo and UI-test wiring: SwiftData in memory + an in-process server, so the same engine,
    /// store and UI code run as in production, just with a different `RemoteAPI`.
    static func simulated(seedData: Bool, deviceID: String) async throws -> AppServices {
        let you = DemoSeeder.you
        let server = InMemoryServer(users: [DemoSeeder.you, DemoSeeder.priya, DemoSeeder.marcus])
        if seedData { await DemoSeeder.seed(server) }

        let network = NetworkSwitch(online: true)
        let remote = LoopbackRemote(server: server, userID: you.id, network: network)
        let store = try PersistenceFactory.makeStore(inMemory: true)
        let session = Session(userID: you.id, displayName: you.name, token: "demo")

        let base = assemble(session: session, store: store, remote: remote, deviceID: deviceID, connectivity: network)
        let demo = DemoControls(server: server, network: network, projects: base.projects, tasks: base.tasks)
        return base.withDemo(demo)
    }

    private static func assemble(session: Session, store: LocalStore, remote: RemoteAPI, deviceID: String, connectivity: ConnectivityMonitoring) -> AppServices {
        let engine = SyncEngine(
            store: store,
            remote: remote,
            configuration: .init(deviceID: deviceID),
            connectivity: connectivity
        )
        return AppServices(
            session: session,
            engine: engine,
            projects: DefaultProjectRepository(store: store, engine: engine, remote: remote),
            tasks: DefaultTaskRepository(store: store, engine: engine),
            conflicts: DefaultConflictRepository(store: store, engine: engine),
            directory: CachedMemberDirectory(remote: remote, defaults: UserDefaults(suiteName: "syncspace.members.\(session.userID)") ?? .standard),
            demo: nil
        )
    }
}

private extension AppServices {
    func withDemo(_ demo: DemoControls) -> AppServices {
        AppServices(session: session, engine: engine, projects: projects, tasks: tasks, conflicts: conflicts, directory: directory, demo: demo)
    }
}
