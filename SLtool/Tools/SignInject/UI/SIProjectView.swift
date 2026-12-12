import SwiftUI
import UniformTypeIdentifiers

/// 单个 IPA 项目的配置页：常规 / 注入 / 签名 三段 + 签名/安装操作。
struct SIProjectView: View {
    let projectID: UUID

    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var tab = 0
    @State private var showDylibPicker = false
    @State private var confirmSign = false
    @State private var confirmInstall = false
    @State private var toast: String?

    private var project: SIProject? {
        workspace.index.projects.first { $0.id == projectID }
    }

    var body: some View {
        Group {
            if let project {
                content(project)
            } else {
                SLEmptyState(icon: "questionmark.folder", title: "项目不存在", message: "它可能已被删除")
            }
        }
        .background(SLTheme.background)
        .navigationTitle(project?.name ?? "项目")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showDylibPicker) {
            DocumentPicker(types: [.data], asCopy: true, allowsMultiple: true, onPick: { _ in }) { urls in
                showDylibPicker = false
                Task { await importDylibs(urls) }
            }
            .ignoresSafeArea()
        }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
    }

    // MARK: - 主体

    @ViewBuilder
    private func content(_ project: SIProject) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("", selection: $tab) {
                    Text("常规").tag(0)
                    Text("注入").tag(1)
                    Text("签名").tag(2)
                }
                .pickerStyle(.segmented)

                switch tab {
                case 0: generalTab(project)
                case 1: injectTab(project)
                default: signTab(project)
                }

                actionSection(project)
            }
            .padding(16)
        }
    }

    // MARK: - 常规

    private func generalTab(_ project: SIProject) -> some View {
        SLCard {
            VStack(alignment: .leading, spacing: 14) {
                SLSectionTitle(text: "应用信息")

                field("显示名称", text: Binding(
                    get: { project.displayName },
                    set: { v in update { $0.displayName = v } }
                ), placeholder: project.name)

                field("Bundle ID", text: Binding(
                    get: { project.bundleID },
                    set: { v in update { $0.bundleID = v } }
                ), placeholder: project.originalBundleID, mono: true)

                field("版本号", text: Binding(
                    get: { project.version },
                    set: { v in update { $0.version = v } }
                ), placeholder: project.version.isEmpty ? "沿用原版本" : project.version)

                field("构建号", text: Binding(
                    get: { project.build },
                    set: { v in update { $0.build = v } }
                ), placeholder: "沿用原构建号")

                VStack(alignment: .leading, spacing: 6) {
                    Text("原始信息")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text("原始包名 \(project.originalBundleID.isEmpty ? "—" : project.originalBundleID)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                    if let at = project.lastSignedAt {
                        Text("上次签名 \(Self.dateText(at))")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }

                Toggle("移除所有扩展（PlugIns）", isOn: Binding(
                    get: { project.removeExtensions },
                    set: { v in update { $0.removeExtensions = v } }
                ))
                .tint(SLTheme.accent)
                .font(.system(size: 12.5))

                Text("留空即沿用 IPA 原值。改 Bundle ID 时，扩展标识会自动按「主 ID + 后缀」对齐。企业证书签名通常保留原始包名即可。")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func field(_ title: String, text: Binding<String>, placeholder: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13, design: mono ? .monospaced : .default))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: - 注入

    private func injectTab(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SLCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SLSectionTitle(text: "dylib 注入（\(project.dylibs.count)）")
                        Spacer()
                        Button {
                            showDylibPicker = true
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(SLTheme.accent)
                        }
                    }

                    if project.dylibs.isEmpty {
                        Text("还没有 dylib。点 + 从「文件」App 选择一个或多个 .dylib。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(project.dylibs) { ref in
                            dylibRow(ref, project: project)
                        }
                    }
                }
            }

            SLCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("工作原理")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text("静态注入会把每个启用的 dylib 复制到 .app/Frameworks/，并在 Mach-O 的 Load Commands 尾部追加一条 LC_LOAD_DYLIB。目标可选主程序、扩展或两者。注入后必须重新签名，安装时生效。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("dylib 加载路径：主程序 @executable_path/Frameworks/，扩展 @executable_path/../../Frameworks/。")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func dylibRow(_ ref: SIDylibRef, project: SIProject) -> some View {
        let exists = workspace.dylibExists(ref)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: exists ? "circlebadge.2.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(exists ? SLTheme.accent : SLTheme.danger)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ref.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    if !exists {
                        Text("文件已丢失，请重新导入")
                            .font(.system(size: 10.5))
                            .foregroundStyle(SLTheme.danger)
                    }
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { ref.enabled },
                    set: { v in update { p in
                        if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].enabled = v }
                    } }
                ))
                .labelsHidden()
                .tint(SLTheme.accent)
            }

            HStack(spacing: 12) {
                Toggle("弱引用", isOn: Binding(
                    get: { ref.weak },
                    set: { v in update { p in
                        if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].weak = v }
                    } }
                ))
                .font(.system(size: 11))
                .tint(SLTheme.accent)

                Picker("目标", selection: Binding(
                    get: { ref.target },
                    set: { v in update { p in
                        if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].target = v }
                    } }
                )) {
                    ForEach(SIInjectTarget.allCases) { t in Text(t.title).tag(t) }
                }
                .pickerStyle(.menu)
                .font(.system(size: 11))
            }

            HStack {
                Spacer()
                Button {
                    update { $0.dylibs.removeAll { $0.id == ref.id } }
                } label: {
                    Text("从项目移除")
                        .font(.system(size: 11))
                        .foregroundStyle(SLTheme.danger)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 6)
    }

    // MARK: - 签名

    private func signTab(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SLCard {
                VStack(alignment: .leading, spacing: 12) {
                    SLSectionTitle(text: "签名来源")
                    Picker("签名来源", selection: Binding(
                        get: { project.signingSource },
                        set: { v in update { $0.signingSource = v } }
                    )) {
                        ForEach(SISigningSource.allCases) { s in Text(s.title).tag(s) }
                    }
                    .pickerStyle(.segmented)

                    Text(project.signingSource.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if project.signingSource == .imported {
                        Divider().opacity(0.3)
                        certPicker(project)
                        profilePicker(project)
                    } else {
                        Text("备用路径复用 SLtool 已登录账号的证书。个人账号每台证书有设备数量限制，批量安装建议使用导入的企业证书。")
                            .font(.system(size: 11))
                            .foregroundStyle(SLTheme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SLCard {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("签完后用 SLtool 自身证书再重签一次", isOn: Binding(
                        get: { workspace.index.useSLtoolResign },
                        set: { v in workspace.setUseSLtoolResign(v) }
                    ))
                    .tint(SLTheme.accent)
                    .font(.system(size: 12.5))
                    Text("备用开关：先用上面的证书签，再用 SLtool 账号证书覆盖重签。需要 SLtool 已登录且配对就绪；不需要可关闭。")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func certPicker(_ project: SIProject) -> some View {
        // 用 UUID 字符串做 tag，空串代表自动匹配，规避 Optional<UUID> 在 Picker 里的 tag 匹配坑。
        Picker("签名证书", selection: Binding(
            get: { project.certificateID?.uuidString ?? "" },
            set: { v in update { $0.certificateID = UUID(uuidString: v) } }
        )) {
            Text("自动匹配").tag("")
            ForEach(workspace.index.certificates) { cert in
                Text("\(cert.subject) · \(SICertificate.dateText(cert.expiry))").tag(cert.id.uuidString)
            }
        }
        .pickerStyle(.menu)
        .font(.system(size: 12.5))
    }

    private func profilePicker(_ project: SIProject) -> some View {
        Picker("描述文件", selection: Binding(
            get: { project.profileID?.uuidString ?? "" },
            set: { v in update { $0.profileID = UUID(uuidString: v) } }
        )) {
            Text("自动匹配").tag("")
            ForEach(workspace.index.profiles) { profile in
                Text("\(profile.name) · \(profile.bundleIdentifier)").tag(profile.id.uuidString)
            }
        }
        .pickerStyle(.menu)
        .font(.system(size: 12.5))
    }

    // MARK: - 操作

    private func actionSection(_ project: SIProject) -> some View {
        VStack(spacing: 10) {
            Button {
                confirmSign = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "signature")
                    Text("签名并打包 IPA")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(SLTheme.accent, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            .disabled(signer.running)

            Button {
                confirmInstall = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.and.arrow.down.on.square.fill")
                    Text("签名并安装到设备")
                        .font(.system(size: 14, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
            .disabled(signer.running)

            if let output = workspace.outputURL(project),
               let signedAt = project.lastSignedAt {
                ShareLink(item: output,
                          preview: SharePreview("\(project.name).ipa", image: Image(systemName: "app.badge"))) {
                    HStack(spacing: 7) {
                        Image(systemName: "square.and.arrow.up")
                        Text("分享已签名 IPA（\(Self.dateText(signedAt))）")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
            }

            if signer.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("\(signer.stage.title)：\(signer.detail)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    // MARK: - 弹层

    @ViewBuilder
    private var confirmOverlay: some View {
        if confirmSign {
            SLConfirmDialog(title: "签名并打包？",
                            message: "会按当前配置改写 Info.plist、注入 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个 dylib，然后用「\(project?.signingSource.title ?? "")」签名。",
                            confirmTitle: "开始") {
                confirmSign = false
                run(kind: .sign)
            } onCancel: { confirmSign = false }
        } else if confirmInstall {
            SLConfirmDialog(title: "签名并安装？",
                            message: "签名完成后直接传输到设备。需要 LocalDevVPN 隧道已连接、配对文件已导入。",
                            confirmTitle: "安装") {
                confirmInstall = false
                run(kind: .install)
            } onCancel: { confirmInstall = false }
        }
    }

    private var toastView: some View {
        Group {
            if let toast {
                SLToast(text: toast, style: .success)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: toast) {
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation { self.toast = nil }
                    }
            } else if let error = signer.errorText {
                SLToast(text: error, style: .danger)
                    .padding(.horizontal, 16).padding(.top, 6)
                    .task(id: error) {
                        try? await Task.sleep(nanoseconds: 5_000_000_000)
                        withAnimation { signer.errorText = nil }
                    }
            }
        }
    }

    private enum RunKind { case sign, install }

    private func run(kind: RunKind) {
        guard let project else { return }
        Task {
            do {
                switch kind {
                case .sign:
                    _ = try await signer.sign(project: project, workspace: workspace)
                    withAnimation { toast = "签名完成" }
                case .install:
                    try await signer.signAndInstall(project: project, workspace: workspace)
                    withAnimation { toast = "已签名并安装" }
                }
            } catch {
                withAnimation { signer.errorText = error.localizedDescription }
            }
        }
    }

    private func importDylibs(_ urls: [URL]) async {
        do {
            let refs = try await workspace.importDylibs(from: urls)
            update { p in
                for ref in refs where !p.dylibs.contains(where: { $0.fileName == ref.fileName }) {
                    p.dylibs.append(ref)
                }
            }
            withAnimation { toast = "已导入 \(refs.count) 个 dylib" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func update(_ mutate: (inout SIProject) -> Void) {
        workspace.updateProject(mutate, id: projectID)
    }

    private static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }
}
