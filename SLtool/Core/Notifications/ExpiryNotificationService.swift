import Foundation
import UserNotifications

/// 签名到期提醒。
///
/// 免费账号 7 天有效期，真正高频的痛点是"忘了点刷新，某天 App 直接打不开"。
/// 这里只做提醒，不假装能在后台替用户重装 App —— 覆盖安装自身必须前台活着。
/// 续签成功后 AppModel 会重排，旧提醒不会重复弹。
enum ExpiryNotificationService {
    private static let prefix = "sl.expiry."
    private static let leadTime: TimeInterval = 24 * 3600

    static func reschedule(apps: [InstalledApp]) async {
        guard await ensureAuthorization() else {
            LogStore.shared.info("未获得通知权限，跳过到期提醒")
            return
        }
        let center = UNUserNotificationCenter.current()
        var wanted = Set<String>()

        for app in apps {
            guard app.expiresAt > Date() else { continue }
            let identifier = prefix + app.bundleIdentifier
            wanted.insert(identifier)

            let fireAt = app.expiresAt.addingTimeInterval(-leadTime)
            // 已经进入最后 24 小时：给一分钟缓冲，避免"到期后才提醒"。
            // identifier 固定，重复重排只会覆盖同一条，不会堆通知。
            let delay = max(60, fireAt.timeIntervalSinceNow)

            let content = UNMutableNotificationContent()
            content.title = "\(app.name) 即将到期"
            content.body = "签名将在 \(dateText(app.expiresAt)) 到期，打开 SLtool 点「刷新」即可继续使用。"
            content.sound = .default
            content.badge = 1

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)) { error in
                if let error {
                    LogStore.shared.warn("到期提醒排程失败 \(app.bundleIdentifier)：\(error.localizedDescription)")
                }
            }
        }

        // 已删除 / 已续签的应用不能继续留着旧提醒
        let pending = await pendingIdentifiers()
        for identifier in pending where identifier.hasPrefix(prefix) && !wanted.contains(identifier) {
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
        }
    }

    private static func ensureAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
    }

    private static func pendingIdentifiers() async -> [String] {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                continuation.resume(returning: requests.map(\.identifier))
            }
        }
    }

    private static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}
