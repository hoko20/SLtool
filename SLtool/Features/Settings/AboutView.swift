import SwiftUI
import UIKit

struct AboutView: View {
    private let features: [(String, String)] = [
        ("Apple ID 登录", "支持双重验证、团队选择"),
        ("证书管理", "自动申请、复用、重新签发"),
        ("配对与设备", "导入配对文件，建立本机通道"),
        ("IPA 安装", "本地文件、分享菜单导入"),
        ("签名流水线", "App ID、描述文件、重签、打包"),
        ("我的应用", "有效期倒计时、单刷 / 全刷、卸载"),
        ("账号授权文件", "浏览 / 导出 / 导入，重装免登录"),
        ("中文界面", "全中文，无多余入口")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                SLCard {
                    HStack(spacing: 14) {
                        SLAppIcon(data: nil, size: 56)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("SLtool")
                                .font(.system(size: 20, weight: .bold))
                            Text("版本 \(AppVersion.marketing) (\(AppVersion.build))")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Text("iOS \(UIDevice.current.systemVersion)")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("功能")
                            .font(.system(size: 14, weight: .semibold))
                        ForEach(features, id: \.0) { item in
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "checkmark.seal.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(SLTheme.success)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.0).font(.system(size: 13, weight: .medium))
                                    Text(item.1).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("说明")
                            .font(.system(size: 14, weight: .semibold))
                        Text("· 免费 Apple ID 签发的应用有效期为 7 天，到期前请在「我的应用」刷新。")
                        Text("· 免费账号同时最多 3 个应用、1 个开发证书。")
                        Text("· 数据保存在 App 私有目录，卸载 App 会一并清除。")
                        Text("· 需要 iOS 16 及以上。")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }
}