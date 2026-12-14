import SwiftUI
import UniformTypeIdentifiers

/// 签名注入工具独立的证书与描述文件库。
/// UI 参考 LCSign「签名证书」页：紧凑证书行 + 绿色勾选 + 剩余天数 + 右上加号菜单。
/// 支持 .p12 / .pfx / .mobileprovision / 证书 zip 包 / 文件夹导入。
struct SICertificateView: View {
    /// 订阅主题：SIPalette 派生自 AppTheme，读一次 theme.accent 建立刷新链，
    /// 否则改主题时本页不重绘，工具栏按钮会卡在旧颜色。与「项目」页一致。
    @EnvironmentObject private var theme: AppTheme
    @StateObject private var workspace = SIWorkspace.shared
    @State private var showFilePicker = false
    @State private var showFolderPicker = false
    @State private var showProfilePicker = false
    @State private var showProfileManager = false
    @State private var detailCert: SICertificate?
    @State private var pendingURLs: [URL] = []
    @State private var importContext = "导入证书"
    @State private var password = ""
    @State private var showPasswordSheet = false
    @State private var importing = false
    @State private var errorText: String?
    @State private var toast: String?
    @State private var renameCert: SICertificate?
    @State private var renameProfile: SIProfile?
    @State private var renameText = ""
    @State private var showExportPicker = false
    @State private var deleteCert: SICertificate?
    @State private var deleteProfile: SIProfile?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                certSection
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(SIPalette.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 30)
        }
        .slPageBackground()
        .tint(theme.accent)
        .navigationTitle("签名证书")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.light, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { showFilePicker = true } label: {
                        Label("导入文件", systemImage: "doc.badge.plus")
                    }
                    Button { showFolderPicker = true } label: {
                        Label("导入文件夹", systemImage: "folder.badge.plus")
                    }
                    Button { showProfilePicker = true } label: {
                        Label("导入描述文件", systemImage: "doc.badge.gearshape")
                    }
                    Divider()
                    Button { showProfileManager = true } label: {
                        Label("管理描述文件", systemImage: "doc.text.magnifyingglass")
                    }
                    Button { prepareBackup() } label: {
                        Label("备份当前证书", systemImage: "square.and.arrow.up")
                    }
                    Button { startImportPrompt(context: "从备份恢复（输入 p12 密码）") } label: {
                        Label("使用存取码恢复", systemImage: "key.viewfinder")
                    }
                    Divider()
                    Button { Task { await refreshAll() } } label: {
                        Label("刷新证书信息", systemImage: "arrow.triangle.2.circlepath")
                    }
                } label: {
                    // 实心主题圆底 + 白色加号，直接依赖 theme.accent 建立刷新链，
                    // 改主题时即时重绘，与「项目」页工具栏一致。
                    ZStack {
                        Circle().fill(theme.accent)
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                    .shadow(color: theme.accent.opacity(0.28), radius: 7, x: 0, y: 3)
                }
                .menuStyle(.borderlessButton)
            }
        }
        .sheet(isPresented: $showFilePicker) {
            DocumentPicker(types: [.data, .zip], asCopy: true) { url in
                showFilePicker = false
                startImport([url], context: "导入证书")
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showFolderPicker) {
            DocumentPicker(types: [.folder], asCopy: true) { url in
                showFolderPicker = false
                startImport([url], context: "导入文件夹里的证书")
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showProfilePicker) {
            DocumentPicker(types: [.data], asCopy: true) { url in
                showProfilePicker = false
                Task { @MainActor in await importProfileDirect(url) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showPasswordSheet) {
            passwordSheet
                .presentationDetents([.height(330)])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showExportPicker) { exportPickerSheet }
        .sheet(isPresented: $showProfileManager) { profileManagerSheet }
        .sheet(item: $detailCert) { cert in certDetailSheet(cert) }
        .sheet(item: $renameCert) { cert in
            renameSheet(title: "重命名证书",
                        text: $renameText,
                        detail: "只改工作区显示名称，不影响 p12 内容。") {
                workspace.renameCertificate(id: cert.id, to: renameText)
                renameCert = nil
                withAnimation { toast = "已重命名" }
            }
        }
        .sheet(item: $renameProfile) { profile in
            renameSheet(title: "重命名描述文件",
                        text: $renameText,
                        detail: "只改工作区显示名称，不影响描述文件内容。") {
                workspace.renameProfile(id: profile.id, to: renameText)
                renameProfile = nil
                withAnimation { toast = "已重命名" }
            }
        }
        .overlay(alignment: .top) { toastView }
        .overlay { deleteOverlay }
    }

    // MARK: - 证书列表

    private var certSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SISection(title: "签名证书",
                      subtitle: "\(workspace.index.certificates.count) 张 · \(workspace.index.profiles.count) 份描述文件")
            if workspace.index.certificates.isEmpty {
                emptyHint("还没有证书", "右上角 + 可导入 .p12 / .pfx、证书 zip 包或整个文件夹。")
            } else {
                ForEach(workspace.index.certificates) { cert in
                    certRow(cert)
                }
            }
        }
    }

    /// 与证书同团队的描述文件（按 teamID 匹配；没有同团队时退回全部，便于查看）。
    private func profiles(for cert: SICertificate) -> [SIProfile] {
        let matched = workspace.index.profiles.filter { $0.teamIdentifier == cert.teamID }
        return matched.isEmpty ? workspace.index.profiles : matched
    }

    private func certRow(_ cert: SICertificate) -> some View {
        let tone = expiryTone(cert.expiry)
        let linked = profiles(for: cert)
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(tone.color.opacity(0.14))
                Image(systemName: cert.isExpired ? "xmark" : "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tone.color)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(cert.teamName.isEmpty ? cert.subject : cert.teamName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(daysText(cert.expiry)) · \(cert.teamID)")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)
                // 描述文件信息直接并入证书行（含剩余天数），不再单独列一段
                if let first = linked.first {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 9))
                        Text("\(first.name) · \(daysText(first.expiry))\(linked.count > 1 ? " +\(linked.count - 1)" : "")")
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(SIPalette.celadon)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { detailCert = cert }

            Spacer(minLength: 4)

            Circle().fill(tone.color).frame(width: 10, height: 10)

            Menu {
                Button { detailCert = cert } label: {
                    Label("查看详情", systemImage: "info.circle")
                }
                Button {
                    renameText = cert.name
                    renameCert = cert
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Button { exportCertificate(cert) } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                Divider()
                Button(role: .destructive) { deleteCert = cert } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SIPalette.secondary)
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
        }
        .padding(13)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: SIPalette.ink.opacity(0.035), radius: 7, x: 0, y: 2)
    }

    // MARK: - 描述文件行（用于「管理描述文件」面板；主列表已并入证书行）

    private func profileRow(_ profile: SIProfile) -> some View {
        let tone = expiryTone(profile.expiry)
        return HStack(spacing: 12) {
            ZStack {
                Circle().fill(tone.color.opacity(0.12))
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(tone.color)
            }
            .frame(width: 28, height: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SIPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(daysText(profile.expiry)) · \(profile.bundleIdentifier)")
                    .font(.system(size: 11))
                    .foregroundStyle(SIPalette.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Circle().fill(tone.color).frame(width: 10, height: 10)

            Menu {
                Button {
                    renameText = profile.name
                    renameProfile = profile
                } label: {
                    Label("重命名", systemImage: "pencil")
                }
                Divider()
                Button(role: .destructive) { deleteProfile = profile } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SIPalette.secondary)
                    .frame(width: 26, height: 30)
                    .contentShape(Rectangle())
            }
        }
        .padding(13)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
        .shadow(color: SIPalette.ink.opacity(0.035), radius: 7, x: 0, y: 2)
    }

    private func emptyHint(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SIPalette.secondary)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(SIPalette.hairline, lineWidth: 0.8)
        )
    }

    // MARK: - 操作

    private func startImport(_ urls: [URL], context: String) {
        guard !urls.isEmpty else { return }
        errorText = nil
        pendingURLs = urls
        importContext = context
        password = ""
        showPasswordSheet = true
    }

    private func startImportPrompt(context: String) {
        errorText = nil
        pendingURLs = []
        importContext = context
        password = ""
        showPasswordSheet = true
    }

    private func runImport() {
        let urls = pendingURLs
        let pw = password
        let context = importContext
        showPasswordSheet = false
        guard !urls.isEmpty else {
            // 「使用存取码恢复」未选文件时，这里再打开文件选择器。
            showFilePicker = true
            return
        }
        Task { @MainActor in
            importing = true
            defer { importing = false }
            do {
                let result = try await workspace.importCertificateSources(from: urls, password: pw)
                pendingURLs = []
                var parts: [String] = []
                if !result.certificates.isEmpty { parts.append("证书 \(result.certificates.count)") }
                if !result.profiles.isEmpty { parts.append("描述文件 \(result.profiles.count)") }
                var message = "已导入 " + parts.joined(separator: " · ")
                if !result.messages.isEmpty {
                    errorText = result.messages.joined(separator: "\n")
                    message += "（部分文件失败）"
                }
                withAnimation { toast = message }
                _ = context
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func importProfileDirect(_ url: URL) async {
        errorText = nil
        do {
            let profile = try await workspace.importProfile(from: url)
            withAnimation { toast = "已导入 \(profile.name)" }
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func prepareBackup() {
        let certs = workspace.index.certificates
        if certs.isEmpty {
            withAnimation { toast = "还没有可备份的证书" }
        } else if certs.count == 1 {
            exportCertificate(certs[0])
        } else {
            showExportPicker = true
        }
    }

    private func exportCertificate(_ cert: SICertificate) {
        guard let url = workspace.certificateShareURL(cert) else {
            errorText = "导出失败：无法复制证书文件"
            return
        }
        SLSharePresenter.present(SLShareItem([url], cleanup: {
            try? FileManager.default.removeItem(at: url)
        }))
        withAnimation { toast = "已打开分享面板" }
    }

    private func refreshAll() async {
        let ids = workspace.index.certificates.map(\.id)
        var ok = 0
        for id in ids {
            do {
                try await workspace.refreshCertificate(id: id)
                ok += 1
            } catch {
                errorText = error.localizedDescription
            }
        }
        withAnimation { toast = "已刷新 \(ok) 张证书信息" }
    }

    // MARK: - 状态文案

    private func daysText(_ expiry: Date) -> String {
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
        if days < 0 { return "已过期 \(abs(days)) 天" }
        return "还剩 \(days) 天过期"
    }

    private func expiryTone(_ expiry: Date) -> SIPalette.Tone {
        let days = Calendar.current.dateComponents([.day], from: Date(), to: expiry).day ?? 0
        if days < 0 { return .danger }
        if days <= 30 { return .warning }
        return .success
    }

    // MARK: - 弹层

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(importContext)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text(pendingURLs.first?.lastPathComponent ?? "选择 .p12 或包含 p12 的 zip / 文件夹")
                .font(.system(size: 11.5))
                .foregroundStyle(SIPalette.secondary)
                .lineLimit(1).truncationMode(.middle)
            SecureField("p12 密码（没有就留空）", text: $password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 14))
                .padding(.horizontal, 12).padding(.vertical, 11)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            Text("zip 包会自动解包并识别里面的 .p12 / .mobileprovision；文件夹会递归查找。")
                .font(.system(size: 10.5))
                .foregroundStyle(SIPalette.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let errorText {
                Text(errorText).font(.system(size: 11)).foregroundStyle(SIPalette.danger)
            }
            HStack(spacing: 10) {
                Button {
                    showPasswordSheet = false
                    pendingURLs = []
                    errorText = nil
                } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button { runImport() } label: {
                    HStack(spacing: 6) {
                        if importing { ProgressView().controlSize(.small).tint(.white) }
                        Text(importing ? "导入中…" : "导入")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                    .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(importing)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
    }

    /// 证书详情：展示证书全部字段 + 同团队描述文件的全部信息（图6「点击查看所有信息」）。
    private func certDetailSheet(_ cert: SICertificate) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(cert.teamName.isEmpty ? cert.subject : cert.teamName)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(SIPalette.ink)
                        Text("\(daysText(cert.expiry)) · \(cert.isExpired ? "已过期" : "有效")")
                            .font(.system(size: 12))
                            .foregroundStyle(expiryTone(cert.expiry).color)
                    }

                    detailGroup("证书信息", [
                        ("显示名称", cert.name),
                        ("证书主题", cert.subject),
                        ("团队名称", cert.teamName),
                        ("Team ID", cert.teamID),
                        ("序列号", cert.serial),
                        ("到期时间", fullDateText(cert.expiry)),
                        ("导入时间", fullDateText(cert.importedAt)),
                        ("私钥文件", cert.p12File),
                    ])

                    let linked = profiles(for: cert)
                    if linked.isEmpty {
                        detailGroup("关联描述文件", [("状态", "暂无。可在右上 + 导入 .mobileprovision")])
                    } else {
                        ForEach(linked) { profile in
                            detailGroup("描述文件：\(profile.name)", [
                                ("名称", profile.name),
                                ("Bundle ID", profile.bundleIdentifier + (profile.isWildcard ? "（通配）" : "")),
                                ("Team ID", profile.teamIdentifier),
                                ("团队名称", profile.teamName),
                                ("设备数量", "\(profile.deviceCount)"),
                                ("到期时间", fullDateText(profile.expiry)),
                                ("剩余天数", daysText(profile.expiry)),
                                ("导入时间", fullDateText(profile.importedAt)),
                                ("文件", profile.file),
                            ])
                        }
                    }
                }
                .padding(16)
            }
            .slPageBackground()
            .navigationTitle("证书详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { detailCert = nil }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func detailGroup(_ title: String, _ rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(SIPalette.celadonDeep)
                .padding(.bottom, 6)
            ForEach(Array(rows.indices), id: \.self) { i in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(rows[i].0)
                        .font(.system(size: 11.5))
                        .foregroundStyle(SIPalette.secondary)
                        .frame(width: 72, alignment: .leading)
                    Text(rows[i].1)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(SIPalette.ink)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 6)
                .overlay(alignment: .bottom) {
                    if i < rows.count - 1 { Rectangle().fill(SIPalette.hairline).frame(height: 0.6) }
                }
            }
        }
        .padding(12)
        .background(SIPalette.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SIPalette.hairline, lineWidth: 0.8))
    }

    private func fullDateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    /// 描述文件管理：重命名 / 删除 / 导入，主列表已并入证书行，这里集中管理。
    private var profileManagerSheet: some View {
        NavigationStack {
            List {
                if workspace.index.profiles.isEmpty {
                    Text("还没有描述文件，可在右上 + 导入 .mobileprovision")
                        .font(.system(size: 12))
                        .foregroundStyle(SIPalette.secondary)
                } else {
                    ForEach(workspace.index.profiles) { profile in
                        profileRow(profile)
                            .listRowBackground(Color.clear)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
            }
            .listStyle(.plain)
            .background(SIPalette.paper)
            .navigationTitle("描述文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showProfileManager = false
                        showProfilePicker = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("完成") { showProfileManager = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var exportPickerSheet: some View {
        NavigationStack {
            List(workspace.index.certificates) { cert in
                Button {
                    showExportPicker = false
                    exportCertificate(cert)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "key.fill").foregroundStyle(SIPalette.celadon)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cert.name).font(.system(size: 13)).foregroundStyle(SIPalette.ink)
                            Text(cert.teamID).font(.system(size: 10.5)).foregroundStyle(SIPalette.secondary)
                        }
                    }
                }
            }
            .navigationTitle("备份证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showExportPicker = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func renameSheet(title: String,
                             text: Binding<String>,
                             detail: String,
                             commit: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(SIPalette.ink)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(SIPalette.secondary)
            TextField("名称", text: text)
                .font(.system(size: 14))
                .padding(.horizontal, 12).padding(.vertical, 11)
                .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            HStack(spacing: 10) {
                Button { renameCert = nil; renameProfile = nil } label: {
                    Text("取消")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.fill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(SIPalette.ink)
                }
                .buttonStyle(.plain)
                Button {
                    if !text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { commit() }
                } label: {
                    Text("保存")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SIPalette.celadon, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .background(SIPalette.card)
        .presentationDetents([.height(250)])
    }

    @ViewBuilder
    private var deleteOverlay: some View {
        if let cert = deleteCert {
            SLConfirmDialog(title: "删除证书？",
                            message: "会删除证书文件，并从所有项目的证书选择里移除。已签名的 IPA 不受影响。",
                            confirmTitle: "删除", confirmRole: .destructive) {
                workspace.deleteCertificate(id: cert.id)
                deleteCert = nil
                withAnimation { toast = "已删除证书" }
            } onCancel: { deleteCert = nil }
        } else if let profile = deleteProfile {
            SLConfirmDialog(title: "删除描述文件？",
                            message: "会删除 \(profile.name)。已签名的 IPA 不受影响。",
                            confirmTitle: "删除", confirmRole: .destructive) {
                workspace.deleteProfile(id: profile.id)
                deleteProfile = nil
                withAnimation { toast = "已删除描述文件" }
            } onCancel: { deleteProfile = nil }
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
            }
        }
    }
}
