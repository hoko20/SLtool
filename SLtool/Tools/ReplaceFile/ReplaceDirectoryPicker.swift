import SwiftUI
import UIKit

/// 替换文件工具的目录选择器：
/// 从 WQFiles 收藏 / 系统容器入口快速进入，或直接输入绝对路径；
/// 进入后用共享文件浏览器逐层浏览，右上角「选择此目录」确认。
struct ReplaceDirectoryPicker: View {
    let title: String
    var initialPath: String?
    let onPick: (String, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var pathInput = ""
    @State private var browsingPath: String?
    @State private var errorText: String?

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

                Text("进入目录后，点右上角 ✓ 选择当前目录。也可以直接粘贴任意 App 容器路径。")
                    .font(.system(size: 11))
                    .foregroundStyle(WQPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            .padding(16)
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
        WQFilesSandboxService.systemRoots.map { QuickPath(path: $0.path, title: $0.title) }
    }

    private func open(_ raw: String, title: String) {
        let path = WQFilesSandboxService.normalizePath(
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        guard path.hasPrefix("/"), path.count > 1 else {
            errorText = "请输入以 / 开头的绝对路径"
            return
        }
        guard WQFilesSandboxService.grant(path) else {
            errorText = WQFilesSandboxService.lastError() ?? "申请沙盒访问权限失败"
            return
        }
        browsingPath = path
        pathInput = path
    }
}
