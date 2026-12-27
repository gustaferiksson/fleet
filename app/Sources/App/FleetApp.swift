import SwiftUI
import UserNotifications
import WidgetKit

@main
struct FleetApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif
    @State private var demo: HostStore?
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    var body: some Scene {
        WindowGroup {
            HostsView(demo: $demo)
                .environment(demo ?? delegate.store)
                .id(demo == nil)
                .onChange(of: delegate.store.hasPush, initial: true) { _, hasPush in
                    if hasPush { delegate.registerForNotifications() }
                }
                #if os(iOS)
                .onOpenURL { delegate.store.open($0.absoluteString) }
                .onChange(of: delegate.store.refreshedAt) { delegate.store.copyToWidget() }
                .onChange(of: delegate.store.hosts, initial: true) {
                    delegate.store.copyToWidget()
                    WidgetCenter.shared.reloadAllTimelines()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .background { WidgetCenter.shared.reloadAllTimelines() }
                }
                #endif
                #if os(macOS)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                #endif
        }
        #if os(macOS)
        .defaultSize(width: 480, height: 800)
        #endif
    }
}

final class AppDelegate: NSObject, UNUserNotificationCenterDelegate {
    let store = HostStore()

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let link = response.notification.request.content.userInfo["link"] as? String else { return }
        store.open(link)
    }

    func registerForNotifications() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            #if os(macOS)
            NSApplication.shared.registerForRemoteNotifications()
            #else
            UIApplication.shared.registerForRemoteNotifications()
            #endif
        }
    }

    private func register(deviceToken: Data) {
        let token = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { await store.register(deviceToken: token) }
    }
}

#if os(macOS)
extension AppDelegate: NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Unit tests run inside the app; keep it out of the Dock and focus.
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil else { return }
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        register(deviceToken: deviceToken)
    }
}
#else
extension AppDelegate: UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        register(deviceToken: deviceToken)
    }
}
#endif
