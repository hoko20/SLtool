import AppIntents
import Foundation

/// AppModel 是 @MainActor；AppIntent.perform 不在主 actor 上。
/// 集中放 @MainActor 桥接方法，perform 只需 await 调用。
@MainActor
private enum IntentBridge {
    static var signedIn: Bool { AppModel.shared.signedIn }

    static func refreshAll() -> Int {
        let count = AppModel.shared.installed.count
        Task { await AppModel.shared.refreshAll() }
        return count
    }

    static func refreshSelf() async throws {
        try await AppModel.shared.refreshSelf()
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

/// Siri / 快捷指令：一键续签全部应用（含 SLtool 自身）。
struct RefreshAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "续签全部应用"
    static var description = IntentDescription("刷新所有已安装应用的签名，包含 SLtool 自身。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "包含 SLtool 自身", default: true)
    var includeSelf: Bool

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        let count = await IntentBridge.refreshAll()
        return .result(dialog: IntentDialog("已开始续签，共 \(count) 个应用（含自身：\(includeSelf ? "是" : "否")）。"))
    }
}

/// 快捷指令：续签 SLtool 自身（不联网下载，用当前包重签）。
struct RefreshSelfIntent: AppIntent {
    static var title: LocalizedStringResource = "续签 SLtool 自身"
    static var description = IntentDescription("重新签名 SLtool 本体，延长 7 天有效期。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        do {
            try await IntentBridge.refreshSelf()
            return .result(dialog: IntentDialog("SLtool 自身续签成功，重启后生效"))
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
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
    }
}
