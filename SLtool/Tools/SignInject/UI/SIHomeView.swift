import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具主页面：独立的 IPA 项目工作区。
struct SIHomeView: View {
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var showIPAImport = false
    @State private var renameTarget: SIProject?
    @State private var renameText = ""
    @State private var deleteTarget: SIProject?
    @State private var toast: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerCard
                toolsRow
                projectSection
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle("签名注入")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showIPAImport = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                }
            }
        }
        .sheet(isPresented: $showIPAImport) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showIPAImport = false
                Task { await importIPA(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $renameTarget) { target in
            renameSheet(target)
                .presentationDetents([.height(240)])
                .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
        .onAppear { SIWorkspace.cleanWork() }
    }

    // MARK: - 顶部说明

    private var headerCard: some View {
        SLCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(SLTheme.accent.opacity(0.14))
                        Image(systemName: "signature")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(SLTheme.accent)
                    }
                    .frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("独立签名工作区")
                            .font(.system(size: 15, weight: .semibold))
                        Text("自己的 IPA / 证书 / dylib，与 SLtool 互不干扰")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                Text("主用导入的企业证书签名，绕开个人账号 3 台设备限制；需要时可用 SLtool 自身证书重签作为备用。静态注入会写入 LC_LOAD_DYLIB，签名后生效。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 全局入口

    private var toolsRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            SLSectionTitle(text: "库管理")
            NavigationLink {
                SICertificateView()
            } label: {
                toolRow(icon: "key.fill",
                        title: "证书与描述文件",
                        subtitle: "\(workspace.index.certificates.count) 张证书 · \(workspace.index.profiles.count) 份描述文件",
                        color: SLTheme.warning)
            }
            .buttonStyle(.plain)
        }
    }

    private func toolRow(icon: String, title: String, subtitle: String, color: Color) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(color.opacity(0.14))
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(color)
            }
            .frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 项目列表

    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SLSectionTitle(text: "IPA 项目（\(workspace.index.projects.count)）")
                Spacer()
            }

            if workspace.index.projects.isEmpty {
                SLCard {
                    VStack(spacing: 10) {
                        Image(systemName: "square.and.arrow.down.on.square")
                            .font(.system(size: 32, weight: .light))
                            .foregroundStyle(SLTheme.accent)
                        Text("还没有项目")
                            .font(.system(size: 15, weight: .semibold))
                        Text("点右上角 + 导入一个 IPA，或从「文件」App 分享进来")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button {
                            showIPAImport = true
                        } label: {
                            Text("导入 IPA")
                                .font(.system(size: 12.5, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                    }
                    .frame(maxWidth: .infinity)
                }
            } else {
                ForEach(workspace.index.projects) { project in
                    NavigationLink {
                        SIProjectView(projectID: project.id)
                    } label: {
                        projectCard(project)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            renameTarget = project
                            renameText = project.name
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(SLTheme.accent)
                        Button(role: .destructive) {
                            deleteTarget = project
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func projectCard(_ project: SIProject) -> some View {
        HStack(spacing: 12) {
            SLAppIcon(data: project.iconFile.flatMap {
                try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
            }, size: 50)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(project.name)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    if project.isSigned {
                        SLBadge(text: "已签名", color: SLTheme.success)
                    } else if project.lastError != nil {
                        SLBadge(text: "失败", color: SLTheme.danger)
                    }
                }
                Text(project.effectiveBundleID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(project.version.isEmpty ? "—" : project.version) · \(project.dylibs.filter { $0.enabled }.count) 个注入 · \(project.signingSource.title)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(13)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - 弹层

    @ViewBuilder
    private var confirmOverlay: some View {
        if let target = deleteTarget {
            SLConfirmDialog(title: "删除项目？",
                            message: "会删除 \(target.name) 的源 IPA、配置与签名产物。公共 dylib 库不受影响。",
                            confirmTitle: "删除",
                            confirmRole: .destructive) {
                workspace.deleteProject(id: target.id)
                deleteTarget = nil
                withAnimation { toast = "已删除" }
            } onCancel: {
                deleteTarget = nil
            }
        }
    }

    private func renameSheet(_ target: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("重命名项目")
                .font(.system(size: 16, weight: .semibold))
            Text("只改工作区显示名称，不影响 IPA 内的 Bundle ID。")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            TextField("名称", text: $renameText)
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            HStack(spacing: 10) {
                Button {
                    renameTarget = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                Button {
                    let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty {
                        workspace.renameProject(id: target.id, to: name)
                    }
                    renameTarget = nil
                    withAnimation { toast = "已重命名" }
                } label: {
                    Text("保存")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SLTheme.card)
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            } else if signer.running {
                SLToast(text: "\(signer.stage.title)：\(signer.detail)", style: .info)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
            } else if let error = signer.errorText {
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    private func importIPA(_ url: URL) async {
        do {
            let project = try await workspace.importIPA(from: url)
            withAnimation { toast = "已导入 \(project.name)" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }
}
