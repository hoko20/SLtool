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
    @State private var toast: String?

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
                    Button { showLogin = true } label: {
                        Label("登录新账号（Apple ID + 验证码）", systemImage: "person.crop.circle.badge.plus")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)

                    Button { showImporter = true } label: {
                        Label("导入凭证文件", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.plain).tint(SLTheme.accent)

                    if let exportURL {
                        ShareLink(item: exportURL, preview: SharePreview("下载账号凭证", image: Image(systemName: "key.fill"))) {
                            Label("导出凭证文件", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button { prepareExport() } label: {
                            Label("导出凭证文件", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.plain).tint(SLTheme.accent)
                        .disabled(store.accounts.isEmpty)
                    }
                } header: {
                    Text("添加与备份")
                } footer: {
                    Text("导出的文件包含 dsid 与会话令牌，等同于账号钥匙，不要发给他人。")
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
                StoreSignInView().environmentObject(model)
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
                Text(account.hasValidSession ? "会话有效 · \(account.storeFront)" : "需要重新登录")
                    .font(.system(size: 10.5))
                    .foregroundStyle(account.hasValidSession ? SLTheme.success : SLTheme.warning)
            }
            Spacer(minLength: 4)
            if !active {
                Button("切换") { store.select(account.id) }
                    .font(.system(size: 12, weight: .medium))
                    .buttonStyle(.bordered).controlSize(.small)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { confirmDelete = account.id } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func prepareExport() {
        let accounts = store.exportAccounts()
        guard !accounts.isEmpty else { return }
        do {
            let data = try JSONEncoder.sl.encode(accounts)
            let url = AppPaths.storeWork.appendingPathComponent("download-accounts.json")
            try data.write(to: url, options: .atomic)
            exportURL = url
        } catch {
            model.banner = "导出失败：\(error.localizedDescription)"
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
                let accounts = try JSONDecoder.sl.decode([StoreAccount].self, from: data)
                let added = try store.importAccounts(accounts)
                toast = "已导入 \(accounts.count) 个账号（新增 \(added)）"
            } catch {
                model.banner = "导入失败：\(error.localizedDescription)"
            }
        case .failure(let err):
            model.banner = "导入失败：\(err.localizedDescription)"
        }
    }
}
