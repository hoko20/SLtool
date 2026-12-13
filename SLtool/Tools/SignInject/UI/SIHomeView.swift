import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具主页面（Workspace）：独立的 IPA 项目工作区。
/// 视觉：参考 LCSign「项目」页——纸感底 + 圆形悬浮按钮 + 圆角项目卡片。
struct SIHomeView: View {
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var showIPAImport = false
    @State private var showHelp = false
    @State private var renameTarget: SIProject?
    @State private var renameText = ""
    @State private var deleteTarget: SIProject?
    @State private var toast: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                brandHeader
                workflowStrip
                libraryRow
                projectSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 32)
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle("项目")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Button {
                        // 证书库由下方 libraryRow 进入，这里给同款入口的无障碍重复无需实现——
                        // 只放真实可用的动作：使用说明。
                        showHelp = true
                    } label: {
                        Label("使用说明", systemImage: "questionmark.circle")
                    }
                    Button {
                        SIWorkspace.cleanWork()
                        withAnimation { toast = "已清理临时文件" }
                    } label: {
                        Label("清理临时文件", systemImage: "broom")
                    }
                } label: {
                    circleIcon("line.3.horizontal", filled: false)
                }
                .menuStyle(.borderlessButton)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showIPAImport = true } label: {
                    circleIcon("plus", filled: true)
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(isPresented: $showIPAImport) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showIPAImport = false
                Task { await importIPA(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showHelp) { helpSheet }
        .sheet(item: $renameTarget) { target in
            renameSheet(target)
                .presentationDetents([.height(250)])
                .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
        .onAppear { SIWorkspace.cleanWork() }
    }

    // MARK: - 圆形按钮

    private func circleIcon(_ symbol: String, filled: Bool) -> some View {
        ZStack {
            Circle().fill(filled ? SIPalette.celadon : SIPalette.card)
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(filled ? .white : SIPalette.ink)
        }
        .frame(width: 34, height: 34)
        .shadow(color: SIPalette.ink.opacity(0.10), radius: 7, x: 0, y: 3)
        .overlay(Circle().stroke(SIPalette.hairline, lineWidth: filled ? 0 : 0.8))
    }

    // MARK: - 品牌头

    private var brandHeader: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(SIPalette.celadon)
                Image(systemName: "signature")
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 50, height: 50)
            .shadow(color: SIPalette.celadon.opacity(0.30), radius: 9, y: 4)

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
        .padding(.horizontal, 2)
    }

    // MARK: - 工作流程条

    private var workflowStrip: some View {
        SICard(padding: 14) {
            VStack(alignment: .leading, spacing: 12) {
                SISection(title: "工作流程", subtitle: "四步完成签名注入")
                HStack(alignment: .top, spacing: 6) {
                    overviewStep("1", "导入", "IPA / 图标", "square.and.arrow.down")
                    overviewStep("2", "配置", "包名 / 证书", "slider.horizontal.3")
                    overviewStep("3", "注入", "插件 / LoadControl", "circlebadge.2")
                    overviewStep("4", "签名", "打包 / 安装", "signature")
                }
            }
        }
    }

    private func overviewStep(_ n: String, _ title: String, _ sub: String, _ icon: String) -> some View {
        VStack(spacing: 5) {
            ZStack {
                Circle().fill(SIPalette.celadonSoft)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SIPalette.celadon)
            }
            .frame(width: 38, height: 38)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text(sub)
                .font(.system(size: 9))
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
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(SIPalette.celadonSoft)
                        Image(systemName: "key.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(SIPalette.celadon)
                    }
                    .frame(width: 44, height: 44)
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
                .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(SIPalette.hairline, lineWidth: 0.8)
                )
                .shadow(color: SIPalette.ink.opacity(0.035), radius: 8, x: 0, y: 3)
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
            }, size: 58)

            VStack(alignment: .leading, spacing: 6) {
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

                // LCSign 风格徽章行：版本 / LoadControl / 插件数
                HStack(spacing: 6) {
                    if !project.version.isEmpty {
                        SIBadge(text: "v\(project.version)", tone: .info)
                    }
                    if project.useLoadControl {
                        SIBadge(text: "LoadControl", tone: .celadon)
                    }
                    SIBadge(text: "插件 \(project.dylibs.filter { $0.enabled }.count)", tone: .neutral)
                }
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SIPalette.tertiary)
        }
        .padding(14)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: SIPalette.ink.opacity(0.04), radius: 8, x: 0, y: 3)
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

    private var helpSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("签名注入 · 使用说明")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            helpLine("1", "导入 IPA", "点 + 或把 IPA 从「文件」App 分享进来，每个 IPA 是一个独立项目。")
            helpLine("2", "配置", "在详情页改名称 / 包名 / 图标，选导入的 P12 + 描述文件（企业证书优先）。")
            helpLine("3", "注入", "添加 .dylib 或 zip/deb 包；LoadControl 支持开关、排序与崩溃自愈。")
            helpLine("4", "签名", "底部「修改并打包」生成 IPA，或直接签名并安装到设备。")
            Text("工具与 SLtool 自身的账号、证书、应用数据完全隔离。Bundle ID 需匹配描述文件的 App ID，或用通配描述文件。")
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.medium])
    }

    private func helpLine(_ n: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(n)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(SIPalette.celadon, in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(SIPalette.ink)
                Text(text).font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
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
