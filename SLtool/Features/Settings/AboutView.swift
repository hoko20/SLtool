import SwiftUI
import UIKit

struct AboutView: View {
    /// 订阅主题：static SLTheme 不构成 SwiftUI 依赖，读一次 theme.accent 让图标随主题重绘。
    @EnvironmentObject private var theme: AppTheme

    private let features: [(String, String)] = [
        ("Apple ID 登录", "邮箱 + 双重验证，多团队切换，凭据只存本机"),
        ("证书与描述文件", "自动申请、跨团队复用，到期前自动续签"),
        ("设备配对", "导入配对文件，与设备建立通信与安装通道"),
        ("应用安装", "支持文件、分享菜单、链接三种导入方式"),
        ("签名流水线", "注册 App ID、生成描述文件、重签、打包一次完成"),
        ("我的应用", "有效期倒计时，单个 / 批量刷新与强制重签"),
        ("容器运行", "IPA 装进沙盒运行，可单独指定签名身份，数据互不影响"),
        ("插件注入", "dylib / framework 按全局或按应用生效，启动前自动检查签名"),
        ("多窗口", "同一应用另起独立进程并行运行，插件注入同样生效"),
        ("运行日志", "应用、启动、崩溃分类查看，支持按文件预览与清理"),
        ("备份与授权", "导出安装记录与授权文件，重装免登录")
    ]

    private let liveContainerURL = URL(string: "https://github.com/LiveContainer/LiveContainer")!
    private let sideStoreURL = URL(string: "https://github.com/SideStore/SideStore")!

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
                                    .foregroundStyle(theme.accent)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.0).font(.system(size: 13, weight: .medium))
                                    Text(item.1)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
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
                        Text("· 免费账号同时最多 3 个应用、1 张开发证书，每年最多注册 10 台设备。")
                        Text("· 容器与插件使用同一张证书重签；更换证书后，容器应用需要重新签名。")
                        Text("· 所有数据保存在 App 私有目录，卸载会一并清除；重要数据请先在「备份与恢复」导出。")
                        Text("· 多窗口会为每个窗口常驻一份独立进程，比较占内存，不用时建议在 Dock 里关闭。")
                        Text("· 插件加载失败时，先看「运行日志」里的签名或沙盒提示，再按提示重签、换证书。")
                        Text("· 需要 iOS 26 及以上。")
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                SLCard {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("开源项目")
                            .font(.system(size: 14, weight: .semibold))
                            .padding(.bottom, 10)

                        Link(destination: liveContainerURL) {
                            projectRow("LiveContainer",
                                       "容器运行、JITLess 动态加载与模块注入的上游实现")
                        }
                        .buttonStyle(.plain)

                        Divider().padding(.vertical, 10)

                        Link(destination: sideStoreURL) {
                            projectRow("SideStore",
                                       "设备配对、免电脑续签与安装流程参考")
                        }
                        .buttonStyle(.plain)

                        Text("SLtool 基于上述开源项目的能力构建，遵循 AGPL-3.0 协议发布。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 12)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(18)
        }
        .background(SLTheme.background)
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func projectRow(_ name: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.up.right.square.fill")
                .font(.system(size: 17))
                .foregroundStyle(theme.accent)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}
