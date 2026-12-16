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
                // 读 theme.accent 建立 @Published 依赖，主题色变化时本视图链重求值。
                .tint(theme.accent)
                // 配色方案跟随底色明暗：底色设为墨黑等深色时切到 dark，
                // 让系统文字/列表自动转浅色，避免深色文字压在黑底上发暗看不清。
                .preferredColorScheme(AppTheme.isLight(theme.backgroundHex) ? .light : .dark)
        }
    }
}