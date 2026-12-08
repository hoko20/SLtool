import SwiftUI
import UIKit

/// 替换文件工具的目录选择器：
/// 从 WQFiles 收藏 / 系统容器入口快速进入，或直接输入绝对路径；
/// 进入后用共享文件浏览器逐层浏览，右上角「选择此目录」确认。
///
/// 系统容器父目录在 iOS 26 上无法直接申请 sandbox token（会报
/// 「当前容器没有签发可用的 sandbox token」）。因此点系统容器入口时
/// 不直接 grant 父目录，而是走 `SandboxAccessService.containers(under:)`
/// 列出子容器，点具体容器时再单独授权——和 WQFiles 的容器列表页同一套逻辑。
struct ReplaceDirectoryPicker: View {
    let title: String
    var initialPath: String?
    let onPick: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pathInput = ""
    @State private var browsingPath: String?
    @State private var errorText: String?

    /// 正在浏览的系统容器父目录：非 nil 时展示子容器列表，而不是直接 grant 父目录。
    @State private var containerRoot: SandboxSystemRoot?
    @State private var entries: [SandboxContainerEntry] = []
    @State private var loadingContainers = false
    @State private var openingID: String?

    private struct QuickPath: Identifiable, Hashable {
        let path: String
        let title: String
        var icon: String = "folder"
        var id: String { path }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let browsingPath {
                    SLFileBrowserView(root: URL(fileURLWithPath: browsingPath, isDirectory: true),
                                      title: "选择目录",
                                      allowsEditing: false,
                                      onClose: { dismiss() },
                                      onPickDirectory: { url in
                                          onPick(url.path, url.lastPathComponent)
                                          dismiss()
                                      })
                } else if let containerRoot {
                    containerList(root: containerRoot)
                } else {
                    quickList
                }
            }
            .background(WQPalette.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(WQPalette.ink)
                }
            }
            .onAppear {
                if let initialPath, !initialPath.isEmpty { pathInput = initialPath }
            }
            .alert("打不开这个目录", isPresented: Binding(get: { errorText != nil },
                                                        set: { if !$0 { errorText = nil } })) {
                Button("好", role: .cancel) { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    private var quickList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                pathCard

                if !favorites.isEmpty {
                    section("WQFiles 收藏") {
                        ForEach(favorites) { item in
                            quickRow(title: item.title, path: item.path, icon: "star.fill")
                        }
                    }
                }

                section("系统容器入口") {
                    ForEach(roots) { item in
                        quickRow(title: item.title, path: item.path, icon: item.icon)
                    }
                }

                Text("系统容器入口会先列出子容器，点具体容器进入；也可以直接粘贴任意 App 容器路径。进入目录后，点右上角 ✓ 选择当前目录。")
                    .font(.system(size: 11))
                    .foregroundStyle(WQPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            .padding(16)
        }
    }

    /// 系统容器父目录下的子容器列表：逐个授权，避开 iOS 26 父目录 grant 失败。
    private func containerList(root: SandboxSystemRoot) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if loadingContainers {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在读取容器列表…")
                            .font(.system(size: 12))
                            .foregroundStyle(WQPalette.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                } else if entries.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(WQPalette.tertiary)
                        Text("没有可显示的容器")
                            .font(.system(size: 13))
                            .foregroundStyle(WQPalette.secondary)
                        Text("这个系统容器可能只在更高版本开放，或当前签名无法枚举。")
                            .font(.system(size: 11))
                            .foregroundStyle(WQPalette.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(entries) { entry in
                            Button { openContainer(entry) } label: {
                                HStack(spacing: 10) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(WQPalette.placeholder)
                                        Image(systemName: "shippingbox")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(WQPalette.ink)
                                    }
                                    .frame(width: 30, height: 30)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.displayName)
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(WQPalette.ink)
                                            .lineLimit(1)
                                        Text(entry.identifier)
                                            .font(.system(size: 10))
                                            .foregroundStyle(WQPalette.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 4)
                                    if openingID == entry.id {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(WQPalette.tertiary)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(openingID != nil)
                        }
                    }
                }

                Text("iOS 26 无法直接授权系统容器父目录，这里按容器逐个授权；点开后即可浏览。")
                    .font(.system(size: 11))
                    .foregroundStyle(WQPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
        .task {
            guard entries.isEmpty else { return }
            loadingContainers = true
            let parent = root.path
            let list = await Task.detached(priority: .userInitiated) {
                SandboxAccessService.containers(under: parent)
            }.value
            entries = list
            loadingContainers = false
        }
    }

    private var pathCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("绝对路径")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WQPalette.secondary)

            HStack(spacing: 8) {
                TextField("/private/var/mobile/Containers/Data/Application/…", text: $pathInput)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(WQPalette.ink)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(10)
                    .background(WQPalette.placeholder, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button {
                    open(pathInput, title: "")
                } label: {
                    Text("打开")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(WQPalette.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(WQPalette.selected, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(WQPalette.secondary)
                .padding(.horizontal, 2)
            content()
        }
    }

    private func quickRow(title: String, path: String, icon: String) -> some View {
        Button { open(path, title: title) } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(WQPalette.placeholder)
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(WQPalette.ink)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(WQPalette.ink)
                        .lineLimit(1)
                    Text(path)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(WQPalette.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WQPalette.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(WQPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var favorites: [QuickPath] {
        WQFilesFavoriteStore.items.map { QuickPath(path: $0.path, title: $0.title, icon: "star.fill") }
    }

    private var roots: [QuickPath] {
        SandboxAccessService.systemRoots.map { QuickPath(path: $0.path, title: $0.title, icon: $0.icon) }
    }

    private func open(_ raw: String, title: String) {
        let path = SandboxAccessService.normalizePath(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard path.hasPrefix("/"), path.count > 1 else {
            errorText = "请输入以 / 开头的绝对路径"
            return
        }

        // 系统容器父目录不能直接授权：进入子容器列表，逐个授权。
        if let root = SandboxAccessService.systemRoots.first(where: { $0.path == path }) {
            entries = []
            containerRoot = root
            return
        }

        guard SandboxAccessService.grant(path) else {
            errorText = SandboxAccessService.lastError() ?? "申请沙盒访问权限失败"
            return
        }
        browsingPath = path
        pathInput = path
    }

    private func openContainer(_ entry: SandboxContainerEntry) {
        guard openingID == nil else { return }
        openingID = entry.id
        Task.detached(priority: .userInitiated) {
            let ok = SandboxAccessService.grant(entry.path)
            let error = ok ? nil : (SandboxAccessService.lastError() ?? "申请沙盒访问权限失败")
            await MainActor.run {
                openingID = nil
                if ok {
                    browsingPath = entry.path
                    pathInput = entry.path
                } else {
                    errorText = error
                }
            }
        }
    }
}
