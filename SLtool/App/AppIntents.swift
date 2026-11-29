import AppIntents
import Foundation

/// Siri / 快捷指令：一键刷新全部应用
struct RefreshAllAppsIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新全部应用"
    static var openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        await AppModel.shared.refreshAll()
        return .result(dialog: "已开始刷新全部应用")
    }
}

struct SLtoolShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RefreshAllAppsIntent(),
                    phrases: ["用 \(.applicationName) 刷新全部应用",
                              "让 \(.applicationName) 续签全部应用"],
                    shortTitle: "刷新全部",
                    systemImageName: "arrow.triangle.2.circlepath")
    }
}