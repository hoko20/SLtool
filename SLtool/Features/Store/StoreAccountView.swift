import SwiftUI
import UniformTypeIdentifiers

/// 下载账号管理：多账号切换、删除、凭证导入导出。
/// 与「设置 → 账号与授权」的签名账号完全独立，互不干扰。
struct StoreAccountView: View {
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
                    Button { prepareExport(ids: nil) } label: {
                        Label("导出全部账号凭证", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)
                    .disabled(store.accounts.isEmpty)
                } header: {
                    Text("添加与备份")
                } footer: {
                    Text("每个账号行左滑可单独「检测有效性 / 只导出此账号」；上面的按钮导出全部账号。文件含 dsid、会话 Cookie 与设备身份，换机/重装后导入即可恢复登录态，通常无需重新输入验证码。等同于账号钥匙，不要发给他人。")
                        .font(.system(size: 11))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(SLTheme.background)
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
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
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
                    prepareExport(ids: [account.id])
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
                prepareExport(ids: [account.id])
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
    private func prepareExport(ids: [String]?) {
        do {
            let data = try store.exportBackupData(ids: ids.map { Set($0) })
            let name = ids?.count == 1
                ? "SLtool-download-account-\(Self.safeFilePart(ids!.first ?? "")).json"
                : "SLtool-download-accounts.json"
            // 放持久目录而不是 tmp：冷启动清理不会让待分享的文件消失。
            let dir = AppPaths.store.appendingPathComponent("Exports", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            exportURL = url
            exportIsSingle = ids != nil
            toast = ids == nil ? "已生成全部账号凭证文件" : "已生成该账号的独立凭证文件"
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
                let added = try store.importBackupData(data)
                toast = "已导入凭证（新增 \(added) 个账号），登录态已恢复"
            } catch {
                model.banner = "导入失败：\(error.localizedDescription)"
            }
        case .failure(let err):
            model.banner = "导入失败：\(err.localizedDescription)"
        }
    }
}
