import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具主页面（Workspace）：独立的 IPA 项目工作区。
/// 视觉：参考 LCSign 的「安静如纸」单色青瓷风。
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
            VStack(alignment: .leading, spacing: 22) {
                brandHeader
                pipelineOverview
                libraryRow
                projectSection
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 28)
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle("签名注入")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showIPAImport = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SIPalette.celadonDeep)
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

    // MARK: - 品牌头

    private var brandHeader: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(SIPalette.celadon)
                Image(systemName: "signature")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 50, height: 50)
            .shadow(color: SIPalette.celadon.opacity(0.28), radius: 8, y: 4)

            VStack(alignment: .leading, spacing: 3) {
                Text("LCSign 工作台")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("导入 · 配置 · 注入 · 签名安装，一步到位")
                    .font(.system(size: 11.5))
                    .foregroundStyle(SIPalette.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - 四步概览

    private var pipelineOverview: some View {
        SICard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                SISection(title: "工作流程", subtitle: "Workspace → Pipeline")
                HStack(alignment: .top, spacing: 8) {
                    overviewStep("1", "导入", "IPA / dylib / 证书", "square.and.arrow.down")
                    overviewStep("2", "配置", "名称 / 包名 / 图标", "slider.horizontal.3")
                    overviewStep("3", "注入", "插件 / LoadControl", "circlebadge.2")
                    overviewStep("4", "签名", "打包 / 安装", "signature")
                }
            }
        }
    }

    private func overviewStep(_ n: String, _ title: String, _ sub: String, _ icon: String) -> some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().fill(SIPalette.celadonSoft)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SIPalette.celadonDeep)
            }
            .frame(width: 38, height: 38)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text(sub)
                .font(.system(size: 9.5))
                .foregroundStyle(SIPalette.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 库入口

    private var libraryRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            SISection(title: "签名资产")
            NavigationLink {
                SICertificateView()
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(SIPalette.celadonSoft)
                        Image(systemName: "key.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(SIPalette.celadonDeep)
                    }
                    .frame(width: 42, height: 42)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("证书与描述文件")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text("\(workspace.index.certificates.count) 张证书 · \(workspace.index.profiles.count) 份描述文件")
                            .font(.system(size: 11))
                            .foregroundStyle(SIPalette.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SIPalette.tertiary)
                }
                .padding(14)
                .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(SIPalette.hairline, lineWidth: 0.8)
                )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - 项目列表

    private var projectSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SISection(title: "IPA 项目", subtitle: "\(workspace.index.projects.count)")
                Spacer()
            }

            if workspace.index.projects.isEmpty {
                emptyProjects
            } else {
                ForEach(workspace.index.projects) { project in
                    NavigationLink { SIProjectView(projectID: project.id) } label: {
                        projectCard(project)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            renameTarget = project
                            renameText = project.name
                        } label: { Label("重命名", systemImage: "pencil") }
                        .tint(SIPalette.celadon)
                        Button(role: .destructive) { deleteTarget = project } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private var emptyProjects: some View {
        SICard(padding: 22) {
            VStack(spacing: 12) {
                ZStack {
                    Circle().fill(SIPalette.celadonSoft)
                    Image(systemName: "app.badge.plus")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(SIPalette.celadon)
                }
                .frame(width: 66, height: 66)
                Text("还没有项目")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("点右上角 + 导入 IPA，或从「文件」App 分享进来")
                    .font(.system(size: 12))
                    .foregroundStyle(SIPalette.secondary)
                    .multilineTextAlignment(.center)
                Button { showIPAImport = true } label: {
                    Text("导入 IPA")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func projectCard(_ project: SIProject) -> some View {
        HStack(spacing: 13) {
            SLAppIcon(data: project.iconFile.flatMap {
                try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
            }, size: 54)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(project.name)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(SIPalette.ink)
                        .lineLimit(1)
                    if project.isSigned {
                        SIBadge(text: "已签名", tone: .success)
                    } else if project.lastError != nil {
                        SIBadge(text: "失败", tone: .danger)
                    }
                }
                Text(project.effectiveBundleID)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if !project.version.isEmpty {
                        Text("v\(project.version)").font(.system(size: 10.5))
                    }
                    Text("\(project.dylibs.filter { $0.enabled }.count) 个插件")
                        .font(.system(size: 10.5))
                    if project.useLoadControl {
                        SIBadge(text: "LoadControl", tone: .celadon)
                    }
                }
                .foregroundStyle(SIPalette.tertiary)
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
        }
        .padding(14)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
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
            } onCancel: { deleteTarget = nil }
        }
    }

    private func renameSheet(_ target: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("重命名项目")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text("只改工作区显示名称，不影响 IPA 内的 Bundle ID。")
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
            TextField("名称", text: $renameText)
                .font(.system(size: 14))
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            HStack(spacing: 10) {
                Button {
                    renameTarget = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button {
                    let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { workspace.renameProject(id: target.id, to: name) }
                    renameTarget = nil
                    withAnimation { toast = "已重命名" }
                } label: {
                    Text("保存")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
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
