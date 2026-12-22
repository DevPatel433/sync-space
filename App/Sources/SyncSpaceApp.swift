import SwiftUI
import UIKit
import UserNotifications

@main
struct SyncSpaceApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var root = RootModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(model: root)
                .task { await root.start() }
                .onOpenURL { root.handle(url: $0) }
        }
        .onChange(of: scenePhase) { _, phase in root.scenePhaseChanged(phase) }
    }
}

/// UIKit entry points that SwiftUI has no equivalent for: push registration, silent pushes,
/// notification taps and background task registration. Each forwards to `PushCoordinator`.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        BackgroundSyncScheduler.register()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in PushCoordinator.shared.didRegister(deviceToken: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        // Expected on the simulator and without the Push entitlement; the app keeps working through foreground sync.
    }

    /// Silent push (`content-available`): sync now, then report whether anything may have changed.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any], fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task { @MainActor in
            let didSync = await PushCoordinator.shared.handleSilentPush()
            completionHandler(didSync ? .newData : .noData)
        }
    }

    /// Show alerts even while the app is open (a teammate assigned you something).
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let userInfo = response.notification.request.content.userInfo
        await MainActor.run { PushCoordinator.shared.handleNotificationTap(userInfo: userInfo) }
    }
}
