import SwiftUI
import UniformTypeIdentifiers

/// 项目详情：LCSign 风格的四步 Pipeline（导入 → 配置 → 注入 → 签名安装）。
struct SIProjectView: View {
    let projectID: UUID
    @StateObject private var workspace = SIWorkspace.shared
    @StateObject private var signer = SISigner.shared
    @State private var step = 0
    @State private var showIPAImport = false
    @State private var showIconPicker = false
    @State private var showDylibPicker = false
    @State private var showArchivePicker = false
    @State private var confirmSign = false
    @State private var confirmInstall = false
    @State private var showCrashInfo = false
    @State private var toast: String?

    private var project: SIProject? { workspace.index.projects.first { $0.id == projectID } }

    var body: some View {
        Group {
            if let project {
                content(project)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "questionmark.folder").font(.system(size: 34)).foregroundStyle(SIPalette.tertiary)
                    Text("项目不存在").font(.system(size: 16, weight: .semibold)).foregroundStyle(SIPalette.ink)
                    Text("它可能已被删除").font(.system(size: 12)).foregroundStyle(SIPalette.secondary)
                }
            }
        }
        .background(SIPalette.paper.ignoresSafeArea())
        .navigationTitle(project?.name ?? "项目")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .sheet(isPresented: $showIconPicker) {
            DocumentPicker(types: [.image], asCopy: true) { url in
                showIconPicker = false
                Task { await pickIcon(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDylibPicker) {
            DocumentPicker(types: [.data], asCopy: true, allowsMultiple: true, onPick: { _ in }) { urls in
                showDylibPicker = false
                Task { await importDylibs(urls) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showArchivePicker) {
            DocumentPicker(types: [.data], asCopy: true, allowsMultiple: true, onPick: { _ in }) { urls in
                showArchivePicker = false
                Task { await importArchives(urls) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showCrashInfo) { crashInfoSheet }
        .overlay(alignment: .top) { toastView }
        .overlay { confirmOverlay }
    }

    // MARK: - 主体

    @ViewBuilder
    private func content(_ project: SIProject) -> some View {
        VStack(spacing: 0) {
            // 顶部步骤指示器（固定）
            SIPipelineSteps(current: step)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(SIPalette.paper)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch step {
                    case 0: stepImport(project)
                    case 1: stepConfigure(project)
                    case 2: stepInject(project)
                    default: stepSign(project)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }

            // 底部上一步 / 下一步导航
            stepNavBar
        }
    }

    private var stepNavBar: some View {
        HStack(spacing: 12) {
            if step > 0 {
                SISecondaryButton(title: "上一步") { withAnimation { step -= 1 } }
            }
            if step < 3 {
                SIPrimaryButton(title: "下一步") { withAnimation { step += 1 } }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(SIPalette.card)
        .overlay(Rectangle().fill(SIPalette.hairline).frame(height: 0.8), alignment: .top)
    }

    // MARK: - Step 01 导入

    private func stepImport(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            stepHeader("01", "导入应用", "源 IPA 与图标")

            SICard {
                HStack(spacing: 14) {
                    Button { showIconPicker = true } label: {
                        ZStack(alignment: .bottomTrailing) {
                            SLAppIcon(data: project.iconFile.flatMap {
                                try? Data(contentsOf: SIPaths.projectDir(project.id).appendingPathComponent($0))
                            }, size: 76)
                            ZStack {
                                Circle().fill(SIPalette.celadon)
                                Image(systemName: "pencil")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                            .frame(width: 22, height: 22)
                            .overlay(Circle().stroke(SIPalette.card, lineWidth: 2))
                        }
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 5) {
                        Text(project.effectiveName)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text(project.effectiveBundleID)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(SIPalette.secondary)
                        HStack(spacing: 8) {
                            SIBadge(text: "v\(project.version.isEmpty ? "—" : project.version)", tone: .neutral)
                            if workspace.sourceExists(project) {
                                SIBadge(text: "源 IPA 就绪", tone: .success)
                            } else {
                                SIBadge(text: "源 IPA 丢失", tone: .danger)
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }

                Divider().background(SIPalette.hairline).padding(.vertical, 4)

                Text("点图标可换成自己的图片；签名时会自动写回 App。源 IPA 丢失时请重新导入。")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                SISecondaryButton(title: "重新导入 IPA", systemImage: "square.and.arrow.down") {
                    showIPAImport = true
                }
            }

            // 重导 IPA 的隐藏入口复用首页的 picker，这里直接换源文件
            .sheet(isPresented: $showIPAImport) {
                DocumentPicker(types: [.data], asCopy: true) { url in
                    showIPAImport = false
                    Task { await replaceSource(url) }
                }
                .ignoresSafeArea()
            }
        }
    }

    private func stepHeader(_ n: String, _ title: String, _ sub: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(n)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(SIPalette.celadon)
            Text(title)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Spacer()
            Text(sub)
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
        }
        .padding(.top, 4)
    }

    // MARK: - Step 02 配置

    private func stepConfigure(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            stepHeader("02", "应用配置", "留空沿用原值")

            SICard {
                VStack(alignment: .leading, spacing: 14) {
                    SISection(title: "应用信息")
                    siField("显示名称", text: Binding(
                        get: { project.displayName },
                        set: { v in update { $0.displayName = v } }
                    ), placeholder: project.name)
                    siField("Bundle ID", text: Binding(
                        get: { project.bundleID },
                        set: { v in update { $0.bundleID = v } }
                    ), placeholder: project.originalBundleID, mono: true)
                    HStack(spacing: 12) {
                        siField("版本号", text: Binding(
                            get: { project.version },
                            set: { v in update { $0.version = v } }
                        ), placeholder: "沿用原版本")
                        siField("构建号", text: Binding(
                            get: { project.build },
                            set: { v in update { $0.build = v } }
                        ), placeholder: "沿用原构建号")
                    }
                    Text("原始包名 \(project.originalBundleID.isEmpty ? "—" : project.originalBundleID)。改 Bundle ID 时扩展标识会自动对齐；企业证书通常保留原包名即可。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(SIPalette.tertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider().background(SIPalette.hairline)

                    Toggle("移除所有扩展（PlugIns）", isOn: Binding(
                        get: { project.removeExtensions },
                        set: { v in update { $0.removeExtensions = v } }
                    ))
                    .font(.system(size: 12.5))
                    .foregroundStyle(SIPalette.ink)
                    .tint(SIPalette.celadon)
                }
            }

            SICard {
                VStack(alignment: .leading, spacing: 12) {
                    SISection(title: "签名来源")
                    Picker("", selection: Binding(
                        get: { project.signingSource },
                        set: { v in update { $0.signingSource = v } }
                    )) {
                        ForEach(SISigningSource.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text(project.signingSource.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SIPalette.secondary)

                    if project.signingSource == .imported {
                        Divider().background(SIPalette.hairline)
                        certPicker(project)
                        profilePicker(project)
                    }
                }
            }

            SICard {
                Toggle("签完后用 SLtool 自身证书再重签", isOn: Binding(
                    get: { workspace.index.useSLtoolResign },
                    set: { workspace.setUseSLtoolResign($0) }
                ))
                .font(.system(size: 12.5))
                .foregroundStyle(SIPalette.ink)
                .tint(SIPalette.celadon)
                Text("备用：先用上面的证书签，再用 SLtool 账号证书覆盖重签。需要 SLtool 已登录且配对就绪。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SIPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func siField(_ title: String, text: Binding<String>, placeholder: String, mono: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 11)).foregroundStyle(SIPalette.secondary)
            TextField(placeholder, text: text)
                .font(.system(size: 13, design: mono ? .monospaced : .default))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func certPicker(_ project: SIProject) -> some View {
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

    // MARK: - Step 03 注入

    private func stepInject(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            stepHeader("03", "插件注入", "\(project.dylibs.count) 个 dylib")

            // LoadControl 模式开关
            SICard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Image(systemName: "gearshape.2.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(SIPalette.celadonDeep)
                        Text("LoadControl 引擎")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { project.useLoadControl },
                            set: { v in update { $0.useLoadControl = v } }
                        ))
                        .labelsHidden()
                        .tint(SIPalette.celadon)
                    }
                    Text(SILoadMode.loadcontrol.detail)
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if project.useLoadControl {
                        Divider().background(SIPalette.hairline)
                        Toggle("崩溃自愈（连续崩溃自动禁用插件）", isOn: Binding(
                            get: { project.crashSelfHeal },
                            set: { v in update { $0.crashSelfHeal = v } }
                        ))
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.ink)
                        .tint(SIPalette.celadon)
                        Button {
                            showCrashInfo = true
                        } label: {
                            Label("崩溃自愈说明", systemImage: "doc.text.magnifyingglass")
                                .font(.system(size: 11.5))
                                .foregroundStyle(SIPalette.celadonDeep)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // 插件列表
            SICard(padding: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SISection(title: "插件列表", subtitle: project.useLoadControl ? "可拖拽排序" : "")
                        Spacer()
                        Menu {
                            Button { showDylibPicker = true } label: {
                                Label("导入 .dylib", systemImage: "plus")
                            }
                            Button { showArchivePicker = true } label: {
                                Label("从 zip / deb 导入", systemImage: "archivebox")
                            }
                        } label: {
                            Image(systemName: "plus.circle.fill")
                                .font(.system(size: 19))
                                .foregroundStyle(SIPalette.celadon)
                        }
                    }

                    if project.dylibs.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "circlebadge.2")
                                .font(.system(size: 26, weight: .light))
                                .foregroundStyle(SIPalette.tertiary)
                            Text("还没有插件。点 + 导入 .dylib 或 zip/deb 包。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(SIPalette.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                    } else {
                        ForEach(Array(project.dylibs.indices), id: \.self) { i in
                            dylibRow(project.dylibs[i], index: i, total: project.dylibs.count, project: project)
                        }
                    }
                }
            }

            if !project.useLoadControl {
                Text("经典模式：每个插件写一条 LC_LOAD_DYLIB，启动即加载。切到 LoadControl 可用开关、排序与崩溃自愈。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(SIPalette.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func dylibRow(_ ref: SIDylibRef, index: Int, total: Int, project: SIProject) -> some View {
        let exists = workspace.dylibExists(ref)
        return HStack(spacing: 9) {
            ZStack {
                Circle().fill(exists ? SIPalette.celadonSoft : SIPalette.fill)
                Image(systemName: exists ? "circlebadge.2.fill" : "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(exists ? SIPalette.celadonDeep : SIPalette.danger)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(ref.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                if !exists {
                    Text("文件已丢失").font(.system(size: 10)).foregroundStyle(SIPalette.danger)
                } else if project.useLoadControl {
                    Text("加载顺序 \(index + 1) / \(total)").font(.system(size: 10)).foregroundStyle(SIPalette.secondary)
                }
            }
            Spacer(minLength: 0)

            if project.useLoadControl {
                // 上移 / 下移：保证排序真实可用（不依赖 List 的 onMove 环境）
                VStack(spacing: 2) {
                    Button {
                        moveDylib(id: ref.id, direction: -1)
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == 0 ? SIPalette.tertiary : SIPalette.celadonDeep)
                    }
                    .disabled(index == 0)
                    Button {
                        moveDylib(id: ref.id, direction: 1)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(index == total - 1 ? SIPalette.tertiary : SIPalette.celadonDeep)
                    }
                    .disabled(index == total - 1)
                }
                .buttonStyle(.plain)

                Button {
                    update { $0.dylibs.removeAll { $0.id == ref.id } }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.danger.opacity(0.75))
                }
                .buttonStyle(.plain)
            }

            Toggle("", isOn: Binding(
                get: { ref.enabled },
                set: { v in update { p in
                    if let i = p.dylibs.firstIndex(where: { $0.id == ref.id }) { p.dylibs[i].enabled = v }
                } }
            ))
            .labelsHidden()
            .tint(SIPalette.celadon)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 4)
        .background(SIPalette.card)
    }

    private func moveDylib(id: UUID, direction: Int) {
        update { p in
            guard let from = p.dylibs.firstIndex(where: { $0.id == id }) else { return }
            let to = from + direction
            guard to >= 0, to < p.dylibs.count else { return }
            p.dylibs.swapAt(from, to)
            for i in p.dylibs.indices { p.dylibs[i].order = i }
        }
    }

    // MARK: - Step 04 签名安装

    private func stepSign(_ project: SIProject) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            stepHeader("04", "签名与安装", "打包 · 传输 · 分享")

            SICard {
                VStack(alignment: .leading, spacing: 10) {
                    SISection(title: "待处理变更")
                    summaryRow("应用", project.effectiveName)
                    summaryRow("Bundle ID", project.effectiveBundleID)
                    summaryRow("签名来源", project.signingSource.title)
                    summaryRow("插件", "\(project.dylibs.filter { $0.enabled }.count) 个启用")
                    summaryRow("加载方式", project.useLoadControl ? "LoadControl" : "经典注入")
                    if project.useLoadControl {
                        summaryRow("崩溃自愈", project.crashSelfHeal ? "开启" : "关闭")
                    }
                    if workspace.index.useSLtoolResign {
                        summaryRow("备用重签", "开启")
                    }
                }
            }

            VStack(spacing: 10) {
                SIPrimaryButton(title: "签名并打包 IPA", systemImage: "signature", loading: signer.running) {
                    confirmSign = true
                }
                SISecondaryButton(title: "签名并安装到设备", systemImage: "square.and.arrow.down.on.square") {
                    confirmInstall = true
                }
                .disabled(signer.running)

                if let output = workspace.outputURL(project), let signedAt = project.lastSignedAt {
                    ShareLink(item: output,
                              preview: SharePreview("\(project.name).ipa", image: Image(systemName: "app.badge"))) {
                        HStack(spacing: 7) {
                            Image(systemName: "square.and.arrow.up")
                            Text("分享已签名 IPA（\(Self.dateText(signedAt))）")
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(SIPalette.hairline, lineWidth: 0.8)
                        )
                    }
                    .buttonStyle(.plain)
                }

                if signer.running {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(SIPalette.celadon)
                        Text("\(signer.stage.title)：\(signer.detail)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(SIPalette.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
    }

    private func summaryRow(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).font(.system(size: 11.5)).foregroundStyle(SIPalette.secondary)
            Spacer()
            Text(v).font(.system(size: 11.5, weight: .medium)).foregroundStyle(SIPalette.ink).lineLimit(1)
        }
    }

    // MARK: - 弹层

    @ViewBuilder
    private var confirmOverlay: some View {
        if confirmSign {
            SLConfirmDialog(title: "签名并打包？",
                            message: "会按当前配置改写 Info.plist、装配 \(project?.dylibs.filter { $0.enabled }.count ?? 0) 个插件，然后签名。",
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

    private var crashInfoSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(SIPalette.celadonDeep)
                Text("崩溃自愈与日志")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
            }
            Text("开启 LoadControl 后，loader 会在目标 App 内接管异常：同一个插件 2 分钟内连续崩溃 3 次，会自动把它列为禁用，下次启动跳过（安全模式），避免无限闪退。")
                .font(.system(size: 12))
                .foregroundStyle(SIPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider().background(SIPalette.hairline)
            VStack(alignment: .leading, spacing: 6) {
                Text("崩溃日志位置")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                Text("Library/Application Support/SILoader/crash.log")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(SIPalette.celadonDeep)
                    .textSelection(.enabled)
                Text("签名注入工具与目标 App 相互隔离，读不到对方沙盒里的日志。要查看请用「沙盒APP应用」进到该 App 容器，按上面的路径打开 crash.log。")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.medium])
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

    private func pickIcon(_ url: URL) async {
        do {
            try await workspace.replaceIcon(projectID: projectID, from: url)
            withAnimation { toast = "图标已更新" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func replaceSource(_ url: URL) async {
        // 重新导入会新建项目；这里就地替换源 IPA 需重建元数据。简单起见：删除旧项目、导入新的。
        guard let old = project else { return }
        let name = old.name
        workspace.deleteProject(id: projectID)
        do {
            let new = try await workspace.importIPA(from: url)
            workspace.renameProject(id: new.id, to: name)
            withAnimation { toast = "源 IPA 已替换" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func importDylibs(_ urls: [URL]) async {
        do {
            let refs = try await workspace.importDylibs(from: urls)
            update { p in
                for ref in refs where !p.dylibs.contains(where: { $0.fileName == ref.fileName }) {
                    var r = ref
                    r.order = p.dylibs.count
                    p.dylibs.append(r)
                }
            }
            withAnimation { toast = "已导入 \(refs.count) 个 dylib" }
        } catch {
            withAnimation { signer.errorText = error.localizedDescription }
        }
    }

    private func importArchives(_ urls: [URL]) async {
        do {
            let refs = try await workspace.importDylibsFromArchives(from: urls)
            update { p in
                for ref in refs where !p.dylibs.contains(where: { $0.fileName == ref.fileName }) {
                    var r = ref
                    r.order = p.dylibs.count
                    p.dylibs.append(r)
                }
            }
            withAnimation { toast = "从压缩包提取 \(refs.count) 个 dylib" }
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
