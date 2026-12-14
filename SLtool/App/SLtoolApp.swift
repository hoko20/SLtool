import SwiftUI
import UserNotifications

final class SLNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // 到期提醒经常发生在用户正开着 SLtool 的时候；只静默写进通知中心等于没提醒。
        completionHandler([.banner, .sound, .badge])
    }
}

final class SLAppDelegate: NSObject, UIApplicationDelegate {
    // UNUserNotificationCenter.delegate 是 weak，必须自己持有
    private let notificationDelegate = SLNotificationDelegate()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = notificationDelegate
        return true
    }
}

@main
struct SLtoolApp: App {
    @StateObject private var model = AppModel.shared
    @StateObject private var theme = AppTheme.shared
    @UIApplicationDelegateAdaptor(SLAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .environmentObject(theme)
                // 读 theme.accent 建立 @Published 依赖：改色时整条视图链重新求值，
                // static 配色（SLTheme / SIPalette）随之更新，且导航栈状态保留。
                .tint(theme.accent)
                .preferredColorScheme(nil)
        }
    }
}