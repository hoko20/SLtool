import SwiftUI
import UIKit
import Darwin

/// WQFiles 首页的顶部状态卡：与 WQFiles 首页一致的检查卡片。
struct WQFilesHeroCard: View {
    let health: SandboxHealth
    let checking: Bool
    let scanProgress: Double?
    let scanFound: Int
    let scanTotal: Int
    let onCheck: () -> Void
    let onReset: () -> Void
    let onLog: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                    Text(statusText)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(tint.opacity(0.13), in: Capsule())

                Spacer(minLength: 4)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("你的所有容器，尽在一处。")
                        .font(.system(size: 21, weight: .bold))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(WQFilesDeviceInfo.summary)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)

                    if let group = health.groupID, !group.isEmpty {
                        Text(group)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("无 App Group")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(SLTheme.danger)
                    }

                    // 扫描统计常驻显示：App 数 / 可访问应用 / 已发现容器路径数。
                    let appTotal = health.appCount > 0 ? health.appCount : scanTotal
                    let containerTotal = scanTotal > 0 ? scanTotal : max(scanFound, appTotal)
                    if appTotal > 0 {
                        Text("\(appTotal) 个 App · \(appTotal) 个可访问应用 / \(containerTotal) 个容器路径")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .trailing, spacing: 6) {
                    if containerBadgeCount > 0 {
                        Text("\(containerBadgeCount) 个容器")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(tint)
                            .monospacedDigit()
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(tint.opacity(0.13), in: Capsule())
                    }
                    statusIcon
                }
            }

            if !checking && (health.level == .failed || health.level == .warning) {
                Text(health.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    onCheck()
                } label: {
                    HStack(spacing: 6) {
                        if checking {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        Text(checking ? "检查中…" : "快速检查")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(SLTheme.accent)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(SLTheme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(checking)

                // 检测区常驻重置入口：访问异常时优先级最高，平时也能手动清理缓存状态。
                Button {
                    onReset()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wrench.and.screwdriver")
                            .font(.system(size: 11, weight: .semibold))
                        Text("重置缓存")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(resetTint)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(resetTint.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(checking)

                Button {
                    onLog()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 12, weight: .semibold))
                        Text("日志")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    /// 右上角徽标只显示「真实容器数」：扫描中的已发现数，或完成后的容器总数。
    /// 绝不使用底层 inode 扫描范围（千万级），那不是容器数量。
    private var containerBadgeCount: Int {
        if scanFound > 0 { return scanFound }
        if scanTotal > 0 { return scanTotal }
        return health.appCount
    }

    private var statusText: String {
        if !checking { return health.title }
        if let scanProgress {
            return "正在扫描容器 \(Int(scanProgress * 100))%"
        }
        return "正在检查访问…"
    }

    private var resetTint: Color {
        health.level == .failed ? SLTheme.danger : SLTheme.accent
    }

    private var tint: Color {
        if checking { return SLTheme.warning }
        switch health.level {
        case .checking: return SLTheme.warning
        case .ok: return SLTheme.success
        case .warning: return SLTheme.warning
        case .failed: return SLTheme.danger
        }
    }

    private var statusIcon: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(tint.opacity(0.16))
            if checking {
                ProgressView()
            } else {
                Image(systemName: iconName)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 58, height: 58)
    }

    private var iconName: String {
        switch health.level {
        case .checking: return "shield.lefthalf.filled"
        case .ok: return "checkmark.shield.fill"
        case .warning: return "exclamationmark.shield.fill"
        case .failed: return "exclamationmark.shield.fill"
        }
    }
}

/// 设备信息（型号、系统版本、Build）。
enum WQFilesDeviceInfo {
    static var summary: String {
        let version = "iOS " + UIDevice.current.systemVersion
        let build = buildNumber.map { " (\($0))" } ?? ""
        return "\(UIDevice.current.model) (\(machineIdentifier)) · \(version)\(build)"
    }

    private static var machineIdentifier: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static var buildNumber: String? {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }
}

struct SandboxSystemRootRow: View {
    let root: SandboxSystemRoot

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: root.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 34, height: 34)
                .background(SLTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(root.title)
                    .font(.system(size: 13.5, weight: .medium))
                Text(root.subtitle)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct WQFilesToolRow: View {
    let title: String
    let subtitle: String
    let icon: String
    var showsChevron = true

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 34, height: 34)
                .background(SLTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.quaternary)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct WQFilesRecentRow: View {
    let item: WQFilesRecentItem

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
                .frame(width: 34, height: 34)
                .background(SLTheme.accent.opacity(0.10),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
                Text(WQFilesPathText.short(item.path))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct WQFilesFavoriteRow: View {
    let item: WQFilesFavorite

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "star.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SLTheme.warning)
                .frame(width: 34, height: 34)
                .background(SLTheme.warning.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13.5, weight: .medium))
                    .lineLimit(1)
                Text(WQFilesPathText.short(item.path))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

/// 路径 / 体积的展示格式。
enum WQFilesPathText {
    static func short(_ path: String) -> String {
        path.replacingOccurrences(of: "/private/var/mobile/Containers/", with: "…/")
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
