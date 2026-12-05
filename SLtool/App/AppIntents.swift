import AppIntents
import Foundation

/// AppModel 是 @MainActor；AppIntent.perform 不在主 actor 上。
/// 集中放 @MainActor 桥接方法，perform 只需 await 调用。
@MainActor
private enum IntentBridge {
    static var signedIn: Bool { AppModel.shared.signedIn }

    static func installedCount() -> Int { AppModel.shared.installed.count }

    /// 批量续签前的统一预检：设备隧道 / 可静默重登的凭据。
    static func prepareRenewal() async throws {
        try await AppModel.shared.prepareAutomationRenewal()
    }

    static func refreshAll(includeSelf: Bool) async {
        // 原来这里是 fire-and-forget 的 Task，Intents 一返回 App 就被系统挂起，
        // 续签跑一半断掉。改为 await，配合静音保活撑到安装结束。
        await AppModel.shared.refreshAll(includeSelf: includeSelf)
    }

    static func refreshSelf() async throws {
        try await AppModel.shared.refreshSelf(forceRenewProfiles: true)
    }

    /// 快捷指令 / 每日自动化：身份不一致就对齐，快到期就续签，没到期直接返回。
    static func maintainSigning() async -> String {
        await AppModel.shared.maintainSigningNow()
    }

    /// 只读：剩余天数（取描述文件与证书里最早的那个）
    static func remainingDays() -> Int {
        guard let first = SelfRenew.earliest() else { return -1 }
        return max(-1, Int(first.date.timeIntervalSinceNow / 86400))
    }

    static func statusText() -> String {
        guard let first = SelfRenew.earliest() else { return "没有读到签名有效期" }
        return "\(SelfRenew.dateText(first.date)) 到期（\(SelfRenew.remainingText(first.date))）"
    }

    static func refreshApp(named name: String) async throws -> String? {
        let target = AppModel.shared.installed.first {
            $0.name.localizedCaseInsensitiveContains(name) ||
            $0.bundleIdentifier.localizedCaseInsensitiveContains(name)
        }
        guard let target else { return nil }
        try await AppModel.shared.refresh(app: target)
        return target.name
    }
}

/// 后台续签超时哨兵：27 秒内没跑完就请求切前台。
private enum IntentRenewTimeout: Error { case timedOut }

/// SideStore 的做法：续签 Intent 默认在后台静默跑，靠静音音频吊住进程；
/// 只有超过 deadline 还没结束，才 requestToContinueInForeground 把 App 切到前台。
/// 绝大多数「没到期直接跳过」的场景 1 秒内返回，用户完全无感。
private extension ForegroundContinuableIntent {
    func runRenewInBackground(_ work: @escaping @Sendable () async throws -> Void) async throws {
        BackgroundTaskManager.shared.start()
        defer { BackgroundTaskManager.shared.stop() }

        // 独立的 Task：即使 taskGroup 在超时后收尾，续签本身也不会被 cancel。
        let renewTask = Task { try await work() }

        let deadline: ContinuousClock.Instant = .now + .seconds(27)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await renewTask.value }
                group.addTask {
                    try await Task.sleep(until: deadline)
                    throw IntentRenewTimeout.timedOut
                }
                for try await _ in group.prefix(1) {
                    group.cancelAll()
                    break
                }
            }
        } catch is IntentRenewTimeout {
            // 后台窗口不够用，请求切前台继续（用户会看到 SLtool 自动跳出来）
            try await requestToContinueInForeground()
        }
    }
}

/// 只读回调盒：Intents 不在主 actor，用 actor 安全传回续签结果文案。
private actor DialogBox {
    private var value = ""
    func set(_ text: String) { value = text }
    func text() -> String { value }
}

/// Siri / 快捷指令：一键续签全部应用（含 SLtool 自身）。
struct RefreshAllAppsIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "续签全部应用"
    static var description = IntentDescription("刷新所有已安装应用的签名，包含 SLtool 自身。运行前需先打开 LocalDevVPN 并连上隧道，否则续签会失败。")
    /// 后台静默续签；27 秒超时才切前台。隧道/配对缺失时快速返回错误。
    static var openAppWhenRun: Bool = false

    @Parameter(title: "包含 SLtool 自身", default: true)
    var includeSelf: Bool

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        let count = await IntentBridge.installedCount()
        do {
            try await runRenewInBackground {
                try await IntentBridge.prepareRenewal()
                await IntentBridge.refreshAll(includeSelf: includeSelf)
            }
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        return .result(dialog: IntentDialog("续签完成，共 \(count) 个应用（含自身：\(includeSelf ? "是" : "否")）。"))
    }
}

/// 快捷指令：续签 SLtool 自身（不联网下载，用当前包重签）。
struct RefreshSelfIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "续签 SLtool 自身"
    static var description = IntentDescription("重新签名 SLtool 本体，延长 7 天有效期。运行前需先打开 LocalDevVPN 并连上隧道，否则续签会失败。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        do {
            try await runRenewInBackground {
                try await IntentBridge.refreshSelf()
            }
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        return .result(dialog: IntentDialog("SLtool 自身续签成功，重启后生效"))
    }
}

/// 快捷指令 / 每日自动化：一次搞定「保持签名有效」。
/// 身份不一致就自动对齐，描述文件快到期就自动续签自身，没到期什么都不做。
/// 建议在「快捷指令 → 自动化 → 每天定时」里挂这个，7 天有效期就再也不会断。
struct MaintainSigningIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "保持签名有效（自动判断）"
    static var description = IntentDescription("检查签名身份与有效期：不一致就自动对齐，快到期就自动续签自身，没到期不做任何事。适合放进快捷指令的每日自动化。运行前需先打开 LocalDevVPN 并连上隧道，否则续签会失败。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID"))
        }
        let box = DialogBox()
        do {
            try await runRenewInBackground {
                let text = await IntentBridge.maintainSigning()
                await box.set(text)
            }
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        let text = await box.text()
        // IntentDialog 只吃 LocalizedStringResource 字面量，String 变量必须走插值，
        // 直接传变量会触发 "missing argument label 'stringLiteral:'" 编译错误。
        return .result(dialog: IntentDialog("\(text)"))
    }
}

/// 快捷指令：只查询，不改任何东西。返回剩余天数，方便自动化里做条件判断。
struct SigningStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "查询签名剩余天数"
    static var description = IntentDescription("只读查询 SLtool 与容器证书的剩余有效期；返回剩余天数（-1 表示没读到）。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<Int> {
        let days = await IntentBridge.remainingDays()
        let text = await IntentBridge.statusText()
        return .result(value: days, dialog: IntentDialog("\(days < 0 ? "没有读到签名有效期" : text)"))
    }
}

/// 快捷指令：按名称续签单个应用。
struct RefreshAppByNameIntent: AppIntent {
    static var title: LocalizedStringResource = "续签指定应用"
    static var description = IntentDescription("按应用名称续签一个已安装的应用。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "应用名称")
    var appName: String

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        do {
            try await IntentBridge.prepareRenewal()
            if let name = try await IntentBridge.refreshApp(named: appName) {
                return .result(dialog: IntentDialog("\(name) 续签成功"))
            } else {
                return .result(dialog: IntentDialog("没有找到名为 \(appName) 的应用"))
            }
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
    }
}

struct SLtoolShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: MaintainSigningIntent(),
                    phrases: ["用 \(.applicationName) 保持签名有效",
                              "让 \(.applicationName) 自动续签"],
                    shortTitle: "保持签名有效",
                    systemImageName: "checkmark.shield")
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: ["用 \(.applicationName) 续签全部应用",
                              "让 \(.applicationName) 刷新全部应用"],
                    shortTitle: "续签全部应用",
                    systemImageName: "arrow.triangle.2.circlepath")
        AppShortcut(intent: RefreshSelfIntent(),
                    phrases: ["用 \(.applicationName) 续签自身",
                              "让 \(.applicationName) 续签 SLtool"],
                    shortTitle: "续签 SLtool 自身",
                    systemImageName: "signature")
        AppShortcut(intent: RefreshAppByNameIntent(),
                    phrases: ["用 \(.applicationName) 续签应用"],
                    shortTitle: "续签指定应用",
                    systemImageName: "arrow.clockwise")
        AppShortcut(intent: SigningStatusIntent(),
                    phrases: ["用 \(.applicationName) 查签名剩余天数"],
                    shortTitle: "签名剩余天数",
                    systemImageName: "hourglass")
    }
}
