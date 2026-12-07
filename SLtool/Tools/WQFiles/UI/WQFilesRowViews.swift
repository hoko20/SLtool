import SwiftUI
import UIKit

/// WQFiles 首页的顶部状态卡：状态胶囊 + 设备/App Group + 重新检查。
struct WQFilesHeroCard: View {
    let health: WQFilesHealth
    let checking: Bool
    let onCheck: () -> Void
    let onReset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                    Text(checking ? "正在检查访问…" : health.title)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(tint.opacity(0.13), in: Capsule())

                Spacer(minLength: 4)

                Button {
                    onCheck()
                } label: {
                    HStack(spacing: 4) {
                        if checking {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(checking ? "检查中…" : "重新检查")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(SLTheme.accent)
                }
                .buttonStyle(.plain)
                .disabled(checking)
            }

            Text("其他 App 的沙盒，集中在这里。")
                .font(.system(size: 19, weight: .bold))
                .fixedSize(horizontal: false, vertical: true)

            Text(deviceLine)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)

            if !checking && (health.level == .failed || health.level == .warning) {
                Text(health.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if health.level == .failed {
                    Button {
                        onReset()
                    } label: {
                        Label("重置访问缓存", systemImage: "wrench.and.screwdriver")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(SLTheme.danger)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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

    private var deviceLine: String {
        let version = "iOS " + UIDevice.current.systemVersion
        guard let group = health.groupID, !group.isEmpty else {
            return version + " · 无 App Group"
        }
        return version + " · " + group
    }
}

/// 设备上的一个沙盒 App。
struct WQFilesAppRow: View {
    let app: WQFilesSandboxApp
    let opening: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SLTheme.accent.opacity(0.12))
                Text(initial)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    if app.isSystem {
                        SLBadge(text: "系统", color: SLTheme.tertiary)
                    }
                }
                Text(app.bundleID)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if opening {
                ProgressView().controlSize(.small)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.quaternary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private var initial: String {
        String(app.name.trimmingCharacters(in: .whitespaces).prefix(1))
    }
}

struct WQFilesSystemRootRow: View {
    let root: WQFilesSystemRoot
    let opening: Bool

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

            if opening {
                ProgressView().controlSize(.small)
            }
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

/// 缓存清理列表行：名称、占用、选中状态。
struct WQFilesCacheRow: View {
    let item: WQFilesCacheItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(SLTheme.accent.opacity(0.12))
                Text(String(item.name.trimmingCharacters(in: .whitespaces).prefix(1)))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SLTheme.accent)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Text("缓存 \(WQFilesPathText.size(item.cacheBytes)) · 临时 \(WQFilesPathText.size(item.tempBytes))")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(WQFilesPathText.size(item.totalBytes))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(selected ? SLTheme.accent : Color.secondary)

            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 18))
                .foregroundStyle(selected ? SLTheme.accent : Color(uiColor: .tertiaryLabel))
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
