import AppIntents
import Foundation

/// Siri / 快捷指令：一键续签全部应用（含 SLtool 自身）。
/// openAppWhenRun = false，纯后台执行，避免每次都把界面弹出来。
struct RefreshAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "续签全部应用"
    static var description = IntentDescription("刷新所有已安装应用的签名，包含 SLtool 自身。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "包含 SLtool 自身", default: true)
    var includeSelf: Bool

    func perform() async throws -> some IntentResult & ProvidesDialog {
        // AppModel 是 @MainActor，Intent 的方法不在主 actor 上，所有访问都要切回主线程
        let summary = await MainActor.run { () -> String in
            let model = AppModel.shared
            guard model.signedIn else { return "请先登录 Apple ID 再续签" }
            let before = model.installed.count
            Task { await model.refreshAll() }
            return "已开始续签，共 \(before) 个应用（含自身：\(includeSelf ? "是" : "否")）。"
        }
        return .result(dialog: summary)
    }
}

/// 快捷指令：续签 SLtool 自身（不联网下载，用当前包重签）。
struct RefreshSelfIntent: AppIntent {
    static var title: LocalizedStringResource = "续签 SLtool 自身"
    static var description = IntentDescription("重新签名 SLtool 本体，延长 7 天有效期。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let signedIn = await MainActor.run { AppModel.shared.signedIn }
        guard signedIn else { return .result(dialog: "请先登录 Apple ID 再续签") }
        do {
            try await MainActor.run { try await AppModel.shared.refreshSelf() }
            return .result(dialog: "SLtool 自身续签成功，重启后生效")
        } catch {
            return .result(dialog: "续签失败：\(error.localizedDescription)")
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
        let signedIn = await MainActor.run { AppModel.shared.signedIn }
        guard signedIn else { return .result(dialog: "请先登录 Apple ID 再续签") }
        let target = await MainActor.run { () -> InstalledApp? in
            AppModel.shared.installed.first {
                $0.name.localizedCaseInsensitiveContains(appName) ||
                $0.bundleIdentifier.localizedCaseInsensitiveContains(appName)
            }
        }
        guard let target else { return .result(dialog: "没有找到名为 \(appName) 的应用") }
        do {
            try await MainActor.run { try await AppModel.shared.refresh(app: target) }
            return .result(dialog: "\(target.name) 续签成功")
        } catch {
            return .result(dialog: "\(target.name) 续签失败：\(error.localizedDescription)")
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
