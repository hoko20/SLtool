import SwiftUI
import UniformTypeIdentifiers

/// 下载账号管理：多账号切换、删除、凭证导入导出。
/// 与「设置 → 账号与授权」的签名账号完全独立，互不干扰。
struct StoreAccountView: View {
    /// 从商店首页「导入凭证」入口进入时自动弹出文件选择器，避免用户再找一次按钮。
    var autoOpenImporter: Bool = false

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = StoreAccountStore.shared

    @State private var showLogin = false
    @State private var showImporter = false
    @State private var confirmDelete: String?
    @State private var exportURL: URL?
    @State private var exportIsSingle = false
    @State private var toast: String?
    @State private var checkingID: String?
    @State private var reverifyAccount: StoreAccount?

    // 备份：导出加密选项、导入密码/冲突策略/预览
    @State private var exportTargetIDs: [String]?
    @State private var exportPassword = ""
    @State private var exportEncrypted = true
    @State private var showExportPassword = false
    /// 导入凭证暂存到沙盒临时文件，@State 只持 URL——避免把几十 MB 的 Data
    /// 挂在视图状态里参与每次刷新 diff，也避免退出页面忘清空时长驻。
    @State private var pendingImportURL: URL?
    @State private var pendingImportIsEncrypted = false
    @State private var importPassword = ""
    @State private var importPolicy: SLImportConflictPolicy = .skipExisting
    @State private var importPreview: [StoreAccount]?
    @State private var showImportReview = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.accounts) { account in
                        accountRow(account)
                    }
                    if store.accounts.isEmpty {
                        Text("还没有下载账号。登录后即可搜索之外的下载能力；浏览商店无需登录。")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                } header: {
                    Text("下载账号 \(store.accounts.count)")
                } footer: {
                    Text("这里的账号只用于从 Apple 商店下载 App，与「设置 → 账号与授权」里的签名账号是两套独立体系，退出其中一个不影响另一个。凭据存在钥匙串，不参与 iCloud 同步。")
                        .font(.system(size: 11))
                }

                Section {
                    Button { reverifyAccount = nil; showLogin = true } label: {
                        Label("登录新账号（Apple ID + 验证码）", systemImage: "person.crop.circle.badge.plus")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)

                    Button { showImporter = true } label: {
                        Label("导入凭证文件", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)

                    if let exportURL {
                        ShareLink(item: exportURL, preview: SharePreview(exportIsSingle ? "单个下载账号凭证" : "全部下载账号凭证",
                                                                         image: Image(systemName: "key.fill"))) {
                            Label(exportIsSingle ? "分享刚导出的单账号凭证" : "分享刚导出的全部凭证",
                                  systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.plain)
                    }
                    Button { exportTargetIDs = nil; exportPassword = ""; showExportPassword = true } label: {
                        Label("导出全部账号凭证", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)
                    .disabled(store.accounts.isEmpty)
                } header: {
                    Text("添加与备份")
                } footer: {
                    Text("导出时可选择密码加密（AES-256-GCM），文件含 dsid、会话 Cookie 与设备身份，换机/重装后导入即可恢复登录态。导入可选择「仅新增」或「覆盖已有」。等同于账号钥匙，不要发给他人。")
                        .font(.system(size: 11))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
            .onAppear {
                if autoOpenImporter { showImporter = true }
            }
            .navigationTitle("下载账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showLogin) {
                StoreSignInView(prefill: reverifyAccount).environmentObject(model)
            }
            .sheet(isPresented: $showExportPassword) {
                exportOptionsSheet
            }
            .sheet(isPresented: $showImportReview) {
                importReviewSheet
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importContentTypes,
                          allowsMultipleSelection: false) { result in
                Task { await importFile(result) }
            }
            .alert("确认删除", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } })) {
                Button("取消", role: .cancel) { confirmDelete = nil }
                Button("删除", role: .destructive) {
                    if let id = confirmDelete { try? store.remove(id) }
                    confirmDelete = nil
                }
            } message: {
                Text("只删除本机的下载账号，不影响 Apple ID 本身，也不影响签名账号。")
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    SLToast(text: toast, style: .success)
                        .padding(.horizontal, 20).padding(.bottom, 24)
                        .task {
                            try? await Task.sleep(nanoseconds: 1_800_000_000)
                            withAnimation { self.toast = nil }
                        }
                }
            }
        }
    }

    /// 凭证导入支持的类型：明文 JSON + 加密备份自定义扩展。
    private var importContentTypes: [UTType] {
        var types: [UTType] = [.json, .data]
        if let backup = UTType(filenameExtension: "slbackup") { types.append(backup) }
        return types
    }

    // MARK: - 导出选项 sheet

    private var exportOptionsSheet: some View {
        NavigationStack {
            Form {
                Section("加密") {
                    Toggle("用密码加密", isOn: $exportEncrypted)
                    Text("加密后为 AES-256-GCM，密码用 PBKDF2 派生密钥。明文文件任何人拿到都能恢复登录态。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if exportEncrypted {
                    Section("备份密码") {
                        SecureField("输入密码（导入时需要）", text: $exportPassword)
                        Text("密码不会被保存。忘记密码将无法恢复这个文件。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button(exportEncrypted ? "生成加密凭证文件" : "生成明文凭证文件") {
                        if exportEncrypted && exportPassword.isEmpty {
                            model.banner = "请先输入备份密码"
                            return
                        }
                        showExportPassword = false
                        prepareExport(ids: exportTargetIDs, encrypted: exportEncrypted, password: exportPassword)
                    }
                    .font(.system(size: 13, weight: .medium))
                }
            }
            .navigationTitle("导出凭证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showExportPassword = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    // MARK: - 导入审核 sheet

    private var importReviewSheet: some View {
        NavigationStack {
            Form {
                if pendingImportIsEncrypted {
                    Section("备份密码") {
                        SecureField("输入备份密码", text: $importPassword)
                            .onSubmit { revealPreview() }
                        Button("解密并预览") { revealPreview() }
                            .font(.system(size: 12))
                    }
                }
                if let preview = importPreview {
                    Section("备份包含 \(preview.count) 个账号") {
                        ForEach(preview) { account in
                            HStack {
                                Image(systemName: "person.circle").foregroundStyle(SLTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(account.displayName).font(.system(size: 12.5))
                                    Text(account.hasValidSession ? "含有效登录凭据" : "仅资料，需重新登录")
                                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    Section("同名账号处理") {
                        Picker("冲突策略", selection: $importPolicy) {
                            ForEach(SLImportConflictPolicy.allCases) { policy in
                                Text(policy.title).tag(policy)
                            }
                        }
                        Text(importPolicy.detail).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Section {
                        Button("确认导入") { confirmImport() }
                            .font(.system(size: 13, weight: .medium))
                    }
                } else if !pendingImportIsEncrypted {
                    Section {
                        Text("正在读取备份内容…").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("导入凭证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImportReview = false; clearPendingImport() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func accountRow(_ account: StoreAccount) -> some View {
        let active = store.activeID == account.id
        return HStack(spacing: 10) {
            Image(systemName: active ? "checkmark.seal.fill" : "person.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(active ? SLTheme.success : SLTheme.accent)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.displayName).font(.system(size: 13, weight: .semibold))
                Text(account.id).font(.system(size: 11)).foregroundStyle(.secondary)
                HStack(spacing: 5) {
                    if checkingID == account.id { ProgressView().scaleEffect(0.55) }
                    Text(account.hasValidSession ? "凭据已保存 · \(account.regionLabel)" : "需要重新登录 · \(account.regionLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(account.hasValidSession ? SLTheme.success : SLTheme.warning)
                }
            }
            Spacer(minLength: 4)
            Menu {
                Button {
                    Task { await check(account) }
                } label: {
                    Label("检测是否有效", systemImage: "checkmark.seal")
                }
                Button {
                    exportTargetIDs = [account.id]; exportPassword = ""; showExportPassword = true
                } label: {
                    Label("只导出此账号凭证", systemImage: "square.and.arrow.up")
                }
                if !active {
                    Button {
                        store.select(account.id)
                    } label: {
                        Label("设为当前下载账号", systemImage: "arrow.left.arrow.right")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 17))
                    .foregroundStyle(SLTheme.accent)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                Task { await check(account) }
            } label: {
                Label("检测", systemImage: "checkmark.seal")
            }
            .tint(SLTheme.accent)

            Button {
                exportTargetIDs = [account.id]; exportPassword = ""; showExportPassword = true
            } label: {
                Label("导出", systemImage: "square.and.arrow.up")
            }
            .tint(SLTheme.tertiary)

            Button(role: .destructive) { confirmDelete = account.id } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// ids=nil 导出全部；传单个账号 ID 则只导出该账号，文件彼此独立、导入不互相覆盖。
    private func prepareExport(ids: [String]?, encrypted: Bool, password: String) {
        do {
            let plain = try store.exportBackupData(ids: ids.map { Set($0) })
            let data = encrypted ? try SLBackupCrypto.encrypt(plain, password: password) : plain
            let suffix = encrypted ? ".slbackup" : ".json"
            let name = ids?.count == 1
                ? "SLtool-download-account-\(Self.safeFilePart(ids!.first ?? ""))\(suffix)"
                : "SLtool-download-accounts\(suffix)"
            // 放持久目录而不是 tmp：冷启动清理不会让待分享的文件消失。
            let dir = AppPaths.store.appendingPathComponent("Exports", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            exportURL = url
            exportIsSingle = ids != nil
            toast = encrypted ? "已生成加密凭证文件" : "已生成凭证文件"
        } catch {
            model.banner = "导出失败：\(error.localizedDescription)"
        }
    }

    private static func safeFilePart(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t@")
        let cleaned = value.components(separatedBy: invalid).joined(separator: "_")
        return String((cleaned.isEmpty ? "account" : cleaned).prefix(60))
    }

    private func check(_ account: StoreAccount) async {
        guard checkingID == nil else { return }
        checkingID = account.id
        defer { checkingID = nil }
        let result = await StoreAuthEngine.shared.checkSession(account)
        if result.valid, let refreshed = result.refreshed {
            // 用 replace 不切换激活账号，避免检测顺手改了当前下载账号。
            try? store.replace(refreshed)
        }
        toast = result.message
        if !result.valid, result.message.contains("重新登录") {
            reverifyAccount = account
            showLogin = true
        }
    }

    private func importFile(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else { return }
            defer { url.stopAccessingSecurityScopedResource() }
            do {
                let data = try Data(contentsOf: url)
                // 备份落到沙盒临时文件，@State 只留 URL；data 是局部量，用完即释放。
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("sl-backup-import-\(UUID().uuidString).json")
                try data.write(to: tmp, options: .atomic)
                pendingImportURL = tmp
                pendingImportIsEncrypted = SLBackupCrypto.isEncrypted(data)
                importPassword = ""
                importPolicy = .skipExisting
                importPreview = nil
                if pendingImportIsEncrypted {
                    // 加密文件必须输密码，先进审核页
                    showImportReview = true
                } else {
                    do {
                        importPreview = try store.previewBackupData(data)
                        showImportReview = true
                    } catch {
                        model.banner = "无法读取凭证文件：\(error.localizedDescription)"
                        clearPendingImport()
                    }
                }
            } catch {
                model.banner = "导入失败：\(error.localizedDescription)"
                clearPendingImport()
            }
        case .failure(let err):
            model.banner = "导入失败：\(err.localizedDescription)"
        }
    }

    /// 审核页里点击「导入」：用当前密码与策略真正写入。
    private func confirmImport() {
        guard let url = pendingImportURL, let data = try? Data(contentsOf: url) else { return }
        do {
            let added = try store.importBackupData(data, password: importPassword, policy: importPolicy)
            toast = "已导入凭证（新增 \(added) 个账号），登录态已恢复"
            showImportReview = false
            clearPendingImport()
        } catch {
            model.banner = "导入失败：\(error.localizedDescription)"
        }
    }

    /// 审核页里输完密码后预览（加密文件需要先解密才能看账号列表）。
    private func revealPreview() {
        guard let url = pendingImportURL, let data = try? Data(contentsOf: url) else { return }
        do {
            importPreview = try store.previewBackupData(data, password: importPassword)
        } catch {
            importPreview = nil
            model.banner = "密码错误或文件无效：\(error.localizedDescription)"
        }
    }

    /// 清掉暂存备份：文件删除 + URL 置空，成功/取消/失败各路径都走这里。
    private func clearPendingImport() {
        if let url = pendingImportURL { try? FileManager.default.removeItem(at: url) }
        pendingImportURL = nil
    }
}
