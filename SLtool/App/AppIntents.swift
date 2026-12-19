import AppIntents
import Foundation

/// AppModel 是 @MainActor；AppIntent.perform 不在主 actor 上。
/// 集中放 @MainActor 桥接方法，perform 只需 await 调用。
@MainActor
private enum IntentBridge {
    static var signedIn: Bool { AppModel.shared.signedIn }

    /// 批量续签前的统一预检：设备隧道 / 可静默重登的凭据。
    static func prepareRenewal() async throws {
        try await AppModel.shared.prepareAutomationRenewal()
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
        let seconds = first.date.timeIntervalSinceNow
        guard seconds > 0 else { return 0 }
        // 向上取整：刚续签完应显示 7 天，而不是截断成 6 天
        return Int((seconds / 86_400).rounded(.up))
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
        // 自身必须切前台才能重装，这个意图没有前台续接能力，
        // 后台调用只会卡在 installd 等待进程让位。
        guard !target.isCurrentApp else {
            throw SLToolError.deviceUnavailable("续签自身请用「续签 SLtool 自身」快捷指令")
        }
        try await AppModel.shared.refresh(app: target)
        return target.name
    }

    /// 只换描述文件、不重装应用；返回成功/失败数量。
    @discardableResult
    static func renewProfiles(includeSelf: Bool,
                              withinDays: Int?) async -> (done: Int, failed: Int) {
        await AppModel.shared.renewProfiles(withinDays: withinDays, includeSelf: includeSelf)
    }

    /// 快捷指令的提前天数：-1 = 不限制（每次都续签）。
    static var shortcutRenewDays: Int? {
        let value = AppModel.shared.settings.shortcutRenewDays
        return value >= 0 ? value : nil
    }

    /// 「保持签名有效」这次会不会真的安装自身（身份不一致或快到期）。
    static func maintainInstallPlanned() -> Bool {
        AppModel.shared.maintainSigningNeedsInstall()
    }

    /// Gnoix 同样的做法：已有任务在跑时先等 1.2 秒，仍然占用就明确返回，
    /// 不叠第二个续签任务，避免两个安装互相踩。
    /// 只看「正在跑」的任务：失败后 failTask 会把 activeTask 留在界面上
    /// （running=false，带 error 供用户点重试），这种残留不能挡住快捷指令，
    /// 否则用户永远只看到「已有任务在进行」，真实失败原因（如需重新登录）被吞掉。
    static func busy() async -> Bool {
        guard isBusy else { return false }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        return isBusy
    }

    /// 忙碌时把当前任务状态一起回给快捷指令，不再只给一句干巴巴的提示。
    static func busyDetail() -> String {
        let app = AppModel.shared
        if let task = app.activeTask, task.running {
            return task.subtitle.isEmpty ? task.title : "\(task.title)：\(task.subtitle)"
        }
        if app.bulkTotal > 0 {
            return "批量续签 \(app.bulkDone)/\(app.bulkTotal)"
        }
        return "任务即将完成"
    }

    /// 最近一次批量续签的顶层失败原因（会话过期/需重新登录等），供快捷指令回传。
    static func lastRenewError() -> String? {
        AppModel.shared.lastRenewError
    }

    private static var isBusy: Bool {
        let app = AppModel.shared
        if app.activeTask?.running == true { return true }
        guard app.bulkTotal > 0 else { return false }
        // 批量续签超过硬超时仍不清零，说明任务已被坏节点拖死：放行，
        // 让用户能重新发起续签，而不是永远卡在「已有任务正在进行」。
        if let started = app.bulkStartedAt,
           Date().timeIntervalSince(started) > AppModel.bulkStallTimeout {
            return false
        }
        return true
    }
}

/// 后台续签超时哨兵：27 秒内没跑完就请求切前台。
private enum IntentRenewTimeout: Error { case timedOut }

/// 续签 Intent 的执行方式。
///
/// 普通应用续签沿用 SideStore 的做法：后台静默跑，靠静音音频吊住进程，
/// 超过 deadline 才 requestToContinueInForeground 把 App 切到前台。
///
/// 但 SLtool 自身续签是「重签 + 重装」：installSelf 会在 2.5 秒后主动让出前台，
/// 后台起跑时进程没让位，installd 会一直等 —— 表现就是快捷指令卡住、
/// 再打开 App 看到任务卡停在「安装中…」。Gnoix 的宿主续签只注入描述文件，
/// 不需要重装，所以没这个问题；SLtool 只能重装，就必须先切前台再跑。
private extension ForegroundContinuableIntent {
    func runRenew(requireForeground: Bool,
                  _ work: @escaping @Sendable () async throws -> Void) async throws {
        BackgroundTaskManager.shared.start()
        defer { BackgroundTaskManager.shared.stop() }

        if requireForeground {
            try await requestToContinueInForeground()
            try await work()
            return
        }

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
            // 关键：切前台后必须等任务真正跑完再返回。
            // 原实现请求完就 return，defer 立刻关掉静音保活，任务在半路被挂起，
            // 对话框却已经报了成功 —— 用户看到的就是「快捷指令卡住 / App 一直安装中」。
            try await renewTask.value
        }
    }
}

/// 只读回调盒：Intents 不在主 actor，用 actor 安全传回续签结果文案。
private actor DialogBox {
    private var value = ""
    func set(_ text: String) { value = text }
    func text() -> String { value }
}

/// 续签数量回传盒：runRenew 的闭包是 @Sendable，不能直接改外面的 var。
private actor RenewCountBox {
    private var value: (done: Int, failed: Int) = (0, 0)
    func set(_ newValue: (done: Int, failed: Int)) { value = newValue }
    func get() -> (done: Int, failed: Int) { value }
}

/// Siri / 快捷指令：一键续签全部应用（含 SLtool 自身）。
struct RefreshAllAppsIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "续签全部应用"
    static var description = IntentDescription("只更换所有已安装应用的描述文件，不重新签名、不重装应用，因此可以在后台快速完成。按「设置 → 安装 → 快捷指令续签提前天数」筛选；留空表示每次都续签。运行前需先打开 LocalDevVPN 并连上隧道。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "包含 SLtool 自身", default: true)
    var includeSelf: Bool

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        if await IntentBridge.busy() {
            let detail = await IntentBridge.busyDetail()
            return .result(dialog: IntentDialog("已有续签任务正在进行（\(detail)），完成后请再试；若一直不动，到「设置 → 账号与授权」确认是否需重新登录"))
        }
        // 先做隧道/凭据预检：缺东西就立刻返回，不要白跑一遍
        do {
            try await IntentBridge.prepareRenewal()
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        let limit = await IntentBridge.shortcutRenewDays
        let box = RenewCountBox()
        do {
            // 优先只注入描述文件；注入被系统拒绝时内部会自愈为覆盖安装
            try await runRenew(requireForeground: false) {
                let result = await IntentBridge.renewProfiles(includeSelf: includeSelf,
                                                              withinDays: limit)
                await box.set(result)
            }
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        let result = await box.get()
        let reason = await IntentBridge.lastRenewError()
        // 一个都没续上、又记到了失败原因（如 Apple 会话过期需重新登录），
        // 直接把原因回传，不再报"续签完成 0 个"让人以为成功了。
        if result.done == 0, let reason, !reason.isEmpty {
            return .result(dialog: IntentDialog("续签未完成：\(reason)"))
        }
        let limitNote = limit.map { "提前 \($0) 天" } ?? "不限天数"
        let selfNote = includeSelf ? "，含 SLtool 自身" : ""
        let failNote = result.failed > 0 ? "，失败 \(result.failed) 个" : ""
        let reasonNote = (result.failed > 0 && reason?.isEmpty == false) ? "。原因：\(reason ?? "")" : ""
        return .result(dialog: IntentDialog("续签完成：成功 \(result.done) 个\(selfNote)\(failNote)（\(limitNote)）\(reasonNote)。优先只更换描述文件；注入被系统拦截时会自动覆盖安装。"))
    }
}

/// 快捷指令：续签 SLtool 自身（不联网下载，用当前包重签）。
struct RefreshSelfIntent: AppIntent, ForegroundContinuableIntent {
    static var title: LocalizedStringResource = "续签 SLtool 自身"
    static var description = IntentDescription("重新签名并覆盖安装 SLtool 本体，延长 7 天有效期。会先打开 App 完成安装。运行前需先打开 LocalDevVPN 并连上隧道，否则续签会失败。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID 再续签"))
        }
        if await IntentBridge.busy() {
            let detail = await IntentBridge.busyDetail()
            return .result(dialog: IntentDialog("已有续签任务正在进行（\(detail)），完成后请再试；若一直不动，到「设置 → 账号与授权」确认是否需重新登录"))
        }
        // 预检放在切前台之前：没开 VPN / 缺配对文件就直接报错，不白跳一次界面
        do {
            try await IntentBridge.prepareRenewal()
        } catch {
            return .result(dialog: IntentDialog("续签失败：\(error.localizedDescription)"))
        }
        do {
            // 自身续签必须在前台完成覆盖安装
            try await runRenew(requireForeground: true) {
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
    static var description = IntentDescription("检查签名身份与有效期：不一致就自动对齐，快到期就自动续签自身，没到期不做任何事。需要安装自身时会先打开 App。适合放进快捷指令的每日自动化。运行前需先打开 LocalDevVPN 并连上隧道，否则续签会失败。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard await IntentBridge.signedIn else {
            return .result(dialog: IntentDialog("请先登录 Apple ID"))
        }
        if await IntentBridge.busy() {
            let detail = await IntentBridge.busyDetail()
            return .result(dialog: IntentDialog("已有续签任务正在进行（\(detail)），完成后请再试；若一直不动，到「设置 → 账号与授权」确认是否需重新登录"))
        }
        // 没到期时只读本地状态、1 秒内返回，不切前台；真要安装才切。
        let needsForeground = await IntentBridge.maintainInstallPlanned()
        let box = DialogBox()
        do {
            try await runRenew(requireForeground: needsForeground) {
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
        if await IntentBridge.busy() {
            let detail = await IntentBridge.busyDetail()
            return .result(dialog: IntentDialog("已有续签任务正在进行（\(detail)），完成后请再试；若一直不动，到「设置 → 账号与授权」确认是否需重新登录"))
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
