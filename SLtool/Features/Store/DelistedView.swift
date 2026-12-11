import SwiftUI

/// 已下架应用：输入 App ID，跨地区查找；公开目录查不到时用占位对象进入详情，
/// 详情页提示需商店账号通过已购记录下载（功能 2 + 4 的入口）。
struct DelistedView: View {
    @EnvironmentObject private var model: AppModel
    let country: String

    @State private var appID = ""
    @State private var result: SLStoreApp?
    @State private var loading = false
    @State private var message: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("用 App ID 找回应用")
                            .font(.system(size: 14, weight: .semibold))
                        Text("已下架的应用在公开商店搜不到，但用 App ID 仍可能查到资料或通过已购记录下载。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            TextField("纯数字 App ID", text: $appID)
                                .keyboardType(.numberPad)
                                .font(.system(size: 13, design: .monospaced))
                            Button("查找") { Task { await lookup() } }
                            .buttonStyle(.borderedProminent)
                            .tint(SLTheme.accent)
                            .controlSize(.small)
                            .disabled(loading || appID.isEmpty)
                        }
                    }
                }

                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                }

                if let message {
                    SLCard {
                        Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }

                if let result {
                    NavigationLink {
                        StoreAppDetailView(app: result).environmentObject(model)
                    } label: {
                        SLCard {
                            StoreAppRow(app: result)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("已下架应用")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func lookup() async {
        let id = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        loading = true
        message = nil
        result = nil
        defer { loading = false }
        let context = SLStoreContext(country: country, platform: .iphone)
        do {
            let apps = try await SLStoreService.shared.search(.appID(id, versionID: nil), context: context)
            if let found = apps.first {
                result = found
            } else {
                // 公开目录查不到：造一个占位对象，详情页引导用已购下载
                var placeholder = SLStoreApp(id: id, name: "未在公开商店找到")
                placeholder.delisted = true
                result = placeholder
                message = "公开商店没查到资料。若这个 App 在你的已购记录里，可从「已购项目」下载。"
            }
        } catch {
            message = error.localizedDescription
        }
    }
}
