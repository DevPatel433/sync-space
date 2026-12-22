import Combine
import Foundation
import SyncCore
import SyncTesting

/// Debug levers for simulated modes: cut the network, make a teammate edit something, or run a
/// scripted conflict. They drive the *real* engine through the same seams the tests use, so what you
/// see in the UI is the production sync path reacting, not a mock of it.
@MainActor
final class DemoControls: ObservableObject {
    @Published private(set) var isOnline = true

    private let server: InMemoryServer
    private let network: NetworkSwitch
    private let projects: ProjectRepository
    private let tasks: TaskRepository
    private var teammateClock = HLClock(node: "priya-device")
    private var editCount = 0

    init(server: InMemoryServer, network: NetworkSwitch, projects: ProjectRepository, tasks: TaskRepository) {
        self.server = server
        self.network = network
        self.projects = projects
        self.tasks = tasks
    }

    func setOnline(_ online: Bool) {
        isOnline = online
        network.setOnline(online)
    }

    /// Priya renames a task on her own device. If you are online it appears live (SSE → pull).
    func simulateTeammateEdit() async {
        guard let task = await firstTask() else { return }
        editCount += 1
        await teammateEdit(task, title: "\(task.title) ✎\(editCount)", aheadByMillis: 0)
    }

    /// Scripted conflict: go offline, edit a title, let Priya edit the same title, come back online.
    /// The merge keeps Priya's (newer) edit on every device and the review banner offers yours back.
    func runConflictScenario() async {
        guard let task = await firstTask() else { return }
        setOnline(false)
        try? await tasks.update(taskID: task.id, edit: TaskEdit(title: "\(task.title) (my version)"))
        await teammateEdit(task, title: "\(task.title) (Priya's version)", aheadByMillis: 1_000)
        try? await Task.sleep(for: .milliseconds(300))
        setOnline(true)
    }

    // MARK: Helpers

    private func teammateEdit(_ task: TaskItem, title: String, aheadByMillis: Int64) async {
        // Priya had seen the stored title (`prev`), then edited it. Her device knows nothing about ours.
        let base = await server.record(id: task.id)?.fields[Field.title]?.stamp
        let now = Int64(Date().timeIntervalSince1970 * 1000) + aheadByMillis
        let stamp = teammateClock.tick(physicalMillis: now)
        let mutation = Mutation(
            id: UUID().uuidString.lowercased(), recordID: task.id, kind: .task, projectID: task.projectID,
            fields: [Field.title: Stamped(value: .string(title), stamp: stamp, prev: base)]
        )
        await server.seed(as: DemoSeeder.priya.id, mutations: [mutation])
    }

    private func firstTask() async -> TaskItem? {
        var projectIterator = projects.observeProjects().makeAsyncIterator()
        guard let project = await projectIterator.next()?.first else { return nil }
        var taskIterator = tasks.observeTasks(projectID: project.id).makeAsyncIterator()
        return await taskIterator.next()?.first
    }
}
