import Foundation
import UIKit
import UserNotifications

/// Bridges the UIKit app delegate callbacks (which arrive before and outside SwiftUI) to whatever
/// services are currently signed in. Handlers are installed on sign-in and removed on sign-out, so
/// a push can never touch the wrong account's data.
///
/// Two kinds of push, both produced by `backend/src/push.js`:
/// - **alert** (`aps.alert`): "Assigned to you". Tapping opens the task via `projectId` / `taskId`.
/// - **silent** (`aps.content-available = 1`): wakes the app so it can sync before the person opens it.
@MainActor
final class PushCoordinator {
    static let shared = PushCoordinator()

    private var syncHandler: (@Sendable () async -> Void)?
    private var tokenHandler: (@Sendable (String) async -> Void)?
    private var openTaskHandler: (@MainActor (_ projectID: String, _ taskID: String) -> Void)?
    private var latestToken: String?
    private var pendingOpen: (projectID: String, taskID: String)?
    private let askedKey = "syncspace.askedForNotifications"

    private init() {}

    func configure(
        sync: @escaping @Sendable () async -> Void,
        registerToken: @escaping @Sendable (String) async -> Void,
        openTask: @escaping @MainActor (_ projectID: String, _ taskID: String) -> Void
    ) {
        syncHandler = sync
        tokenHandler = registerToken
        openTaskHandler = openTask

        if let latestToken { Task { await registerToken(latestToken) } }
        if let pending = pendingOpen { pendingOpen = nil; openTask(pending.projectID, pending.taskID) }

        // Tokens can change, so re-register on every launch if the person already said yes.
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            if settings.authorizationStatus == .authorized { UIApplication.shared.registerForRemoteNotifications() }
        }
    }

    func reset() {
        syncHandler = nil
        tokenHandler = nil
        openTaskHandler = nil
    }

    /// Asked the first time the person opens a board, i.e. once they have something to be notified about,
    /// instead of an unexplained prompt at first launch.
    func requestAuthorizationIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: askedKey) else { return }
        UserDefaults.standard.set(true, forKey: askedKey)
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { UIApplication.shared.registerForRemoteNotifications() }
    }

    // MARK: Callbacks from AppDelegate

    func didRegister(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        latestToken = token
        if let tokenHandler { Task { await tokenHandler(token) } }
    }

    /// Returns whether new data may have arrived (maps to `UIBackgroundFetchResult`).
    func handleSilentPush() async -> Bool {
        guard let syncHandler else { return false }
        await syncHandler()
        return true
    }

    func handleNotificationTap(userInfo: [AnyHashable: Any]) {
        guard let projectID = userInfo["projectId"] as? String, let taskID = userInfo["taskId"] as? String else { return }
        if let openTaskHandler { openTaskHandler(projectID, taskID) } else { pendingOpen = (projectID, taskID) }
    }

    func runBackgroundSync() async {
        await syncHandler?()
    }
}
