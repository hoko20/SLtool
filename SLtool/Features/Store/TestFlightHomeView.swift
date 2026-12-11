import SwiftUI

/// TestFlight 首页（功能 11，实验性）。完整实现需要 TestFlight 账号会话与 SINF 注入，
/// 先做界面骨架与说明，具体拉取在下载引擎之后接入。
struct TestFlightHomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "airplane").foregroundStyle(SLTheme.accent)
                            Text("TestFlight（实验性）").font(.system(size: 14, weight: .semibold))
                        }
                        Text("可下载测试中的应用，原生免解密直装。需要单独登录 TestFlight 账号，与商店账号、签名账号三者互相独立。")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("测试中", systemImage: "circle.fill").font(.system(size: 13, weight: .medium))
                        Label("平台不兼容", systemImage: "exclamationmark.triangle").font(.system(size: 13, weight: .medium))
                        Label("以往测试", systemImage: "clock").font(.system(size: 13, weight: .medium))
                        Divider()
                        Text("TestFlight 拉取与安装正在接入中，请稍后更新版本。")
                            .font(.system(size: 11)).foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("TestFlight")
        .navigationBarTitleDisplayMode(.inline)
    }
}
