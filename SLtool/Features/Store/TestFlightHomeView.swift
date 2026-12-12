import SwiftUI

/// TestFlight 入口。当前 SLtool 没有 AppleAuth 设备模拟登录链路，无法建立 TestFlight
/// 会话（需要 Mac/iPhone 双设备握手 + GSA 2FA + PET 换取 Store 会话 + hardware20 设备标识）。
/// 这里如实说明边界与前置条件，不放假的登录按钮误导用户。
struct TestFlightHomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "airplane").foregroundStyle(SLTheme.accent)
                            Text("TestFlight 测试版").font(.system(size: 14, weight: .semibold))
                        }
                        Text("可安装开发者分发的测试版 App，保持 TestFlight 的身份与更新通道。与商店下载、签名账号是三套独立体系。")
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        SLSectionTitle(text: "当前状态")
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(SLTheme.warning)
                            Text("尚未接入 TestFlight 会话").font(.system(size: 12.5, weight: .medium))
                        }
                        Text("TestFlight 的账号登录与包下载，依赖一套独立的 Apple 设备模拟认证（Mac/iPhone 双设备握手 → GSA 验证码 → PET 换取商店会话 → 20 字节设备标识）。SLtool 现有的商店登录不产生这套凭据，因此暂时无法读取你的测试列表。")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        SLSectionTitle(text: "为什么不能直接照搬 ipadn")
                        bullet("ipadn 的 TestFlight 模块整体包在 canImport(TestFlightKit) 条件编译里。")
                        bullet("TestFlightKit 的登录与解密又依赖另一个独立模块 AppleAuth，该模块不在开源源码中。")
                        bullet("也就是说，开源版 ipadn 本身也要额外拿到 AppleAuth 才能启用 TestFlight，不是仓库里现成可编译的功能。")
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        SLSectionTitle(text: "替代方案")
                        bullet("测试版 App 若同时上架 App Store，可到「商店 → 已购项目」直接下载安装。")
                        bullet("手上有测试版 IPA 文件时，用「下载任务 → 导入 IPA 解密」或「我的应用 → 安装 IPA」处理。")
                        bullet("需要原生直装时，确保已导入 RPPairing 配对文件并使用「原生安装（正版直装）」。")
                    }
                }

                Text("要启用完整的 TestFlight 拉取与安装，下一步需要引入等效的 AppleAuth 设备认证模块（GSA/PET + hardware20），这是一次独立的原生链路移植。")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("TestFlight")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("•").foregroundStyle(SLTheme.accent)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
