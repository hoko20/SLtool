import SwiftUI
import UIKit

struct AboutView: View {
    private let features: [(String, String)] = [
        ("Apple ID 登录", "双重验证、多团队切换，凭据只存本机"),
        ("证书与描述文件", "自动申请、跨团队复用、到期前自动续签"),
        ("配对与设备", "导入配对文件，与设备建立通信通道"),
        ("应用安装", "从文件、分享菜单或链接导入 IPA"),
        ("签名流水线", "自动注册 App ID、生成描述文件、重签并打包"),
        ("我的应用", "有效期倒计时、单个 / 批量刷新、强制重签"),
        ("容器运行", "把 IPA 装进沙盒运行，可单独指定签名身份"),
        ("插件注入", "导入 dylib / framework，按应用或全局生效"),
        ("多窗口", "同一个应用另起独立进程并行运行（默认关闭）"),
        ("备份与授权", "导出安装记录与授权文件，重装免登录")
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
                        Text("· 免费 Apple ID 签发的应用有效期为 7 天，到期前在「我的应用」刷新即可续期。")
                        Text("· 免费账号同时最多 3 个应用、1 张开发证书、每年 10 台设备。")
                        Text("· 数据保存在 App 私有目录，卸载会一并清除；「备份与恢复」可先导出记录。")
                        Text("· 多窗口会为每个窗口常驻一份独立进程，不用时建议关闭。")
                        Text("· 需要 iOS 26 及以上。")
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