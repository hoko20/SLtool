import SwiftUI
import SideSign

struct CertificateView: View {
    @EnvironmentObject private var model: AppModel

    @State private var record: CertificateRecord?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let record {
                    SLInfoCard(title: "当前证书", rows: [
                        ("序列号", record.serial),
                        ("类型", "开发证书"),
                        ("有效期", Self.dateText(record.expiry))
                    ])
                } else {
                    SLCard {
                        SLEmptyState(icon: "seal",
                                     title: "还没有证书",
                                     message: "安装应用时会自动申请，也可以现在手动创建")
                    }
                }

                SLPrimaryButton(title: working ? "创建中…" : (record == nil ? "创建证书" : "重新创建证书"),
                                systemImage: "seal.fill",
                                enabled: !working && model.signedIn) {
                    Task { await create() }
                }

                if !model.signedIn {
                    Text("请先在设置中登录 Apple ID")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                if let error {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(SLTheme.danger)
                }

                Text("重新创建会吊销该账号下旧的开发证书。免费账号同时只能持有一个开发证书。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("签名证书")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { record = CertificateService.shared.stored() }
    }

    private func create() async {
        guard let account = model.account else { return }
        working = true
        error = nil
        defer { working = false }
        do {
            record = try await CertificateService.shared.ensure(team: account.team,
                                                              session: account.session,
                                                              forceNew: true)
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }
}