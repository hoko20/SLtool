import Foundation
import UIKit

/// 一次容器启动失败的全部现场。
///
/// 为什么要专门做这个：guest 被内核 `cs_invalid_page()` 掐死时不会走任何信号，
/// 用户态连一条 crash 都留不下来，界面上只剩「闪退」。能说话的就三处：
///   1. 宿主在启动前写下的快照（双方签名身份、entitlements、加载策略）；
///   2. guest 进程自己写的阶段日记（最后停在哪一步）；
///   3. 宿主的日志。
/// 把这三处拼成一份可直接分享的 txt，排查就不用再靠猜。
///
/// 整个工具跑在主线程：它要读 AppModel.shared.account（MainActor 隔离），
/// 调用点也都在界面的 .task 里，没必要为这点文本抠并发。
@MainActor
enum LaunchDiagnostics {

    static func text(error: String, app: ContainerApp?) -> String {
        var lines: [String] = []
        lines.append("SLtool 容器启动诊断")
        lines.append("时间：\(stamp())")
        lines.append("版本：\(AppVersion.marketing) (\(AppVersion.build))")
        lines.append("系统：iOS \(UIDevice.current.systemVersion) · \(deviceModel())")
        lines.append("")

        lines.append("── 本次应用 ──")
        if let app {
            lines.append("name=\(app.name) version=\(app.version) build=\(app.buildVersion)")
            lines.append("bundle=\(app.bundleIdentifier) folder=\(app.folder)")
            lines.append("size=\(app.sizeText) importedAt=\(stamp(app.importedAt))")
            lines.append("noTweaks=\(AppTweakStore.isNoTweaks(for: app) ? 1 : 0) favorite=\(app.favorite == true ? 1 : 0)")
        } else {
            lines.append("(未指定)")
        }
        lines.append("")

        lines.append("── 启动快照（宿主在 kill 之前写下）──")
        let home = NSHomeDirectory()
        let snapshotPath = AppPaths.support.appendingPathComponent("last-launch.txt").path
        if let snapshot = try? String(contentsOfFile: snapshotPath, encoding: .utf8), !snapshot.isEmpty {
            lines.append(snapshot)
        } else {
            lines.append("(没有快照：这次失败发生在写快照之前，或宿主路径已变)")
        }
        lines.append("")

        lines.append("── 启动链（宿主请求重启 → 新进程接管）──")
        let trace = SLContainerRuntime.bootTrace()
        if trace.isEmpty {
            lines.append("(没有记录：这一版之前还没写过启动链)")
        } else {
            lines.append(String(trace.suffix(4000)))
        }
        lines.append("")

        lines.append("── guest 阶段日记 ──")
        // 日记写在宿主自己的 Library/Caches 里（constructor 里 HOME 还没被换掉），
        // 老版本曾放在 Documents，两处都查一遍。
        let journalCandidates = [home + "/Library/Caches/sl-guest.log", home + "/Documents/sl-guest.log"]
        var journalFound = false
        for journalPath in journalCandidates {
            if let journal = try? String(contentsOfFile: journalPath, encoding: .utf8), !journal.isEmpty {
                lines.append("[\(journalPath)]")
                lines.append(String(journal.suffix(4000)))
                journalFound = true
                break
            }
        }
        if !journalFound {
            lines.append("(没有日记：guest 进程可能根本没起来)")
        }
        lines.append("")

        lines.append("── 错误原文 ──")
        lines.append(error.isEmpty ? "(无)" : error)
        lines.append("")

        lines.append("── 签名身份 ──")
        if let identity = try? ContainerSigner.signingIdentity(account: AppModel.shared.account) {
            lines.append("source=\(identity.source) team=\(identity.teamID) serial=\(String(identity.serial.prefix(16)))")
        } else {
            lines.append("(没有可用证书)")
        }
        lines.append("host.team=\(HostIdentity.teamID ?? "-") host.hasCMS=\(HostIdentity.hasCertificateChain ? 1 : 0)")
        if let diagnosis = ContainerSigner.hostIdentityMatch(account: AppModel.shared.account) {
            lines.append("host.match=\(diagnosis.matched ? 1 : 0) via=\(diagnosis.source)")
        } else {
            lines.append("host.match=unknown（宿主没有 CMS 链，无从比对）")
        }
        lines.append("")

        lines.append("── 容器布局 ──")
        lines.append("root=\(AppPaths.container.path)")
        lines.append("documents=\(AppPaths.documents.path)")
        lines.append("")

        lines.append("── 宿主日志（最近 60 条）──")
        for entry in LogStore.shared.entries.suffix(60) {
            lines.append("[\(stamp(entry.date))] \(entry.level.label) \(entry.text)")
        }
        return lines.joined(separator: "\n")
    }

    /// 启动快照里记录的 guest bundle id。
    /// 冷启动时错误来自上一条 guest 日记，此时界面上没有「刚点过的应用」，
    /// 用它把失败弹窗的「再试一次」接回具体的应用，避免还要用户自己再找一遍。
    static func lastGuestBundleID() -> String? {
        let path = AppPaths.support.appendingPathComponent("last-launch.txt").path
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("guest.id=") {
            let value = line.dropFirst("guest.id=".count)
            return value.isEmpty ? nil : String(value)
        }
        return nil
    }

    /// 写到 Documents 下并返回 URL，供 ShareLink / 分享面板使用
    static func write(error: String, app: ContainerApp?) -> URL? {
        let text = text(error: error, app: app)
        // 每次失败都会写一份完整诊断，反复排障时 Documents 里会堆一堆 txt。
        // 只留最近 3 份，够对比前后几次现场了。
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: AppPaths.documents,
                                                    includingPropertiesForKeys: [.contentModificationDateKey]) {
            let old = files.filter {
                $0.lastPathComponent.hasPrefix("SLtool-diagnostic-") && $0.pathExtension == "txt"
            }.sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            for stale in old.dropFirst(3) { try? fm.removeItem(at: stale) }
        }
        let name = "SLtool-diagnostic-\(Int(Date().timeIntervalSince1970)).txt"
        let url = AppPaths.documents.appendingPathComponent(name)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            LogStore.shared.warn("诊断文件写入失败：\(error.localizedDescription)")
            return nil
        }
    }

    private static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        let mirror = Mirror(reflecting: info.machine)
        let identifier = mirror.children.reduce(into: "") { result, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            result.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }
}
