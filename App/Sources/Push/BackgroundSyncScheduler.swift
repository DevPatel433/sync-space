import BackgroundTasks
import Foundation

/// Opportunistic background sync via `BGAppRefreshTask`.
///
/// iOS decides when (and whether) to run it, usually based on how often the person uses the app, so it is
/// a safety net. The fast path is silent push (`PushCoordinator.handleSilentPush`) and the foreground
/// path is `scenePhase == .active`. All three call the same idempotent `syncNow()`.
enum BackgroundSyncScheduler {
    static let identifier = "com.syncspace.refresh"

    /// Must run before `application(_:didFinishLaunchingWithOptions:)` returns.
    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            handle(refresh)
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { /* Not fatal: simulator, Background App Refresh disabled, or too many pending requests. */ }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule() // keep the chain going before doing any work

        let work = Task { @MainActor in
            await PushCoordinator.shared.runBackgroundSync()
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        // iOS can stop the task at any time; cancel so the engine unwinds instead of being killed mid-write.
        task.expirationHandler = { work.cancel() }
    }
}
