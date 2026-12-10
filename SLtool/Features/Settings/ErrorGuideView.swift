import SwiftUI

/// 错误对照表：按"错误签名 + 关键词"检索，给出原因和操作步骤。
/// 这里收录的是 SLtool 自己踩过、并且已经验证过根因的坑，不放泛泛的网络搜索结论。
struct ErrorGuideView: View {
    @State private var query = ""

    private var filtered: [Entry] {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return Entry.all }
        return Entry.all.filter { entry in
            entry.title.localizedCaseInsensitiveContains(keyword)
                || entry.keywords.contains { $0.localizedCaseInsensitiveContains(keyword) }
                || entry.cause.localizedCaseInsensitiveContains(keyword)
                || entry.steps.localizedCaseInsensitiveContains(keyword)
        }
    }

    var body: some View {
        List {
            Section {
                Text("输入错误码或原文片段（如 137、9401、1100、code signature invalid），直接定位原因和操作。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

            ForEach(filtered) { entry in
                NavigationLink {
                    detail(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Image(systemName: entry.icon)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(entry.color)
                                .frame(width: 22)
                            Text(entry.title)
                                .font(.system(size: 14, weight: .semibold))
                            Spacer(minLength: 4)
                            Text(entry.category)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.10), in: Capsule())
                        }
                        Text(entry.keywords.prefix(3).joined(separator: " · "))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 3)
                }
            }

            if filtered.isEmpty {
                Section {
                    Text("没有匹配的条目。可以先复制错误原文到「运行日志」里搜，或看启动失败详情里的诊断文件。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(SLTheme.background)
        .navigationTitle("错误对照表")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "搜错误码或关键词")
    }

    private func detail(_ entry: Entry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                card(title: "错误特征", text: entry.keywords.joined(separator: "\n"), icon: "magnifyingglass")
                card(title: "真正的原因", text: entry.cause, icon: entry.icon)
                card(title: "怎么修", text: entry.steps, icon: "wrench.and.screwdriver")
                if !entry.note.isEmpty {
                    card(title: "补充说明", text: entry.note, icon: "info.circle")
                }
            }
            .padding(16)
        }
        .background(SLTheme.background)
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func card(title: String, text: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(SLTheme.accent)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(SLTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    struct Entry: Identifiable {
        let id = UUID()
        let title: String
        let category: String
        let keywords: [String]
        let cause: String
        let steps: String
        let note: String
        let icon: String
        let color: Color

        static let all: [Entry] = [
            Entry(title: "多窗口 137：Service does not support the specified action",
                  category: "多窗口",
                  keywords: ["OSLaunchdErrorDomain Code=137", "Service does not support the specified action", "RBSLaunchRequest Code=5", "未拿到 request identifier"],
                  cause: "PKHost 拉起 appex 时漏了 createInstanceWithUUID：直接把 discover 返回的 plugin 传给 readyPlugIns，launchd 认为动作不匹配。上游 hook 是 discover → createInstanceWithUUID → readyPlugIns，中间一步不能少。",
                  steps: "更新到最新版。已补齐 PKHost 完整链路（含 createInstanceWithUUID），失败时自动回退 NSExtension。若仍失败，到「设置 → 运行日志 → 容器」看 launchd 的原始拒绝原因。",
                  note: "这个错误与 Info.plist 缺键、__TEXT,__info_plist 段无关；宿主 SLtool 自己也没有那个段，但运行正常。",
                  icon: "rectangle.on.rectangle", color: SLTheme.danger),
            Entry(title: "9401：Bundle ID 不可申请",
                  category: "安装",
                  keywords: ["9401", "is not available", "A valid provisioning profile for this executable was not found"],
                  cause: "原始 Bundle ID 已被别的账号/团队注册，免费账号额度不足或团队类型不匹配。",
                  steps: "安装时勾选「给 Bundle ID 加团队后缀」，或点错误提示里的「改用团队 ID 重新安装」。也可在「我的应用」里删掉不用的 App ID 腾名额。",
                  note: "只有真正的 9401 才按包名占用处理；503/网络超时不要误判成名额满。",
                  icon: "number", color: SLTheme.warning),
            Entry(title: "1100：登录会话过期",
                  category: "账号",
                  keywords: ["1100", "session has expired", "登录已过期"],
                  cause: "Apple 的 GrandSlam 令牌被提前作废（同一 Apple ID 在别处登录、长时间空闲、Anisette 变了）。",
                  steps: "本机存过密码时会自动静默重登并重试一次；仍失败才到登录页重新登录。登录时会自动优先请求受信任设备，少跑一次短信流程。",
                  note: "批量刷新共用一个 Anisette 会话（30 秒窗口），避免为每个应用各打一次认证请求反而触发 1100。",
                  icon: "person.crop.circle.badge.exclamationmark", color: SLTheme.warning),
            Entry(title: "0xe8008018：签名身份失效",
                  category: "签名",
                  keywords: ["0xe8008018", "identity used to sign your code was invalid"],
                  cause: "证书被 Apple 吊销或本地 p12 已过期。本机缓存会自动清掉，下次重试申请新证书。",
                  steps: "直接点「重试」；如果是容器应用，还要点「一键对齐：用这张证书重签 SLtool 本体」，否则宿主和 guest 仍不是同一张证书。",
                  note: "证书列表请求失败时绝不能当成「证书不存在」——那会误吊销团队里所有证书。",
                  icon: "checkmark.seal", color: SLTheme.danger),
            Entry(title: "code signature invalid (errno=1)",
                  category: "容器",
                  keywords: ["code signature invalid", "errno=1", "cs_invalid_page"],
                  cause: "内核拒绝加载 guest。先看诊断里的 blob / declared 是否相等、hasMainBinary 是否为 1；两者都正常就说明 dyld 阶段已过，问题在别处。",
                  steps: "blob≠declared：重新刷新让签名器修正 SuperBlob 长度。hasMainBinary=0：用 SecCodeSigner 重签。都正常却仍崩：继续看异常栈与 TCC 特征。",
                  note: "已经进了 main 再被杀，通常不是签名问题，而是应用自身的容器检测或签名绑定校验。",
                  icon: "signature", color: SLTheme.danger),
            Entry(title: "OSStatus -67048：framework 签名失败",
                  category: "容器",
                  keywords: ["67048", "errSecCSInternalError", "未能完成操作", "framework 签名失败", "lib-dynload"],
                  cause: "启动前重签时 Frameworks 下的 Mach-O 报「未能完成操作（OSStatus -67048）」。多数情况是旧版 zsign / CodeSignKit 留下的签名块结构损坏，SecCodeSigner 读旧签名时就失败；少数情况是证书链缺 Apple 中间证书。",
                  steps: "更新到最新版：签名器会先剥掉旧签名再重签，并对证书链错误自动安装中间证书重试；v6 标记会让所有容器应用强制重签一次。若仍失败，到「设置 → 签名证书」确认是当前这张证书，必要时重签宿主。",
                  note: "Flutter / Python 这类带大量 framework 的 IPA 最容易触发；少量 framework 时可能只报个别的 -67048，根因相同。",
                  icon: "signature", color: SLTheme.warning),
            Entry(title: "TCC 隐私违规：CRASHING_DUE_TO_PRIVACY_VIOLATION",
                  category: "容器",
                  keywords: ["CRASHING_DUE_TO_PRIVACY_VIOLATION", "tccd_send", "SIGABRT"],
                  cause: "guest 是 dlopen 进宿主进程的，tccd 按审计令牌认为客户端是 SLtool，读的是宿主 Info.plist，而不是 guest 的。",
                  steps: "宿主 Info.plist 必须包含对应 NS*UsageDescription。0.6.68 已补齐全部 33 个权限描述键，升级即可。",
                  note: "特征：entered-main 之后 SIGABRT，栈里有 TCC → libxpc → libdispatch。与签名、dyld 无关。",
                  icon: "hand.raised.fingers.spread", color: SLTheme.danger),
            Entry(title: "插件加载失败：image not found / TweakLoader missing",
                  category: "插件",
                  keywords: ["image not found", "TweakLoader", ".load-errors.json", "Library/MobileSubstrate"],
                  cause: "越狱插件依赖 /usr/lib/libsubstrate.dylib、/var/jb/...、.jbroot 等绝对路径，未越狱设备上不存在；或者 dylib 架构/签名不匹配。",
                  steps: "到插件页看红色标记和黄色依赖提示：红色是 dlopen 失败，黄色是静态依赖缺失。能加载成功但应用崩溃时，用「关闭插件后再试」做 A/B 定位。",
                  note: "插件能 dlopen 不代表安全：hook 副作用导致的崩溃不会出现在 .load-errors.json 里，只能靠无插件模式排除。",
                  icon: "puzzlepiece.extension", color: SLTheme.warning),
            Entry(title: "Missing app group / 多窗口组件缺失",
                  category: "多窗口",
                  keywords: ["Missing app group", "PlugIns/LiveProcess.appex", "application-groups"],
                  cause: "App Group 没在生成描述文件之前关联，或「重签自身」把 appex 剥掉了。",
                  steps: "先确认安装包含 PlugIns/LiveProcess.appex（需要 0.6.89+ 的安装包）；再到设置里重签自身一次，让 Portal 关联 App Group。0.6.93 起自身签名不再剥离扩展。",
                  note: "App Group 名字必须随团队变化：group.<TeamID>.com.hoko20.SLtool。",
                  icon: "square.stack.3d.up", color: SLTheme.warning),
            Entry(title: "application-identifier entitlement does not match",
                  category: "安装",
                  keywords: ["application-identifier", "entitlement does not match", "前缀"],
                  cause: "主 Bundle ID 加了团队后缀后，appex 的 CFBundleIdentifier 仍是旧前缀，系统安装校验失败。",
                  steps: "更新到 0.6.89+：签名前会把每个 .appex 的标识改成「当前主 id + .扩展目录名」。",
                  note: "App Extension 不需要单独注册 App ID，复用宿主的即可；单独申请会白烧免费账号名额。",
                  icon: "app.badge.checkmark", color: SLTheme.danger),
            Entry(title: "already exists in file system",
                  category: "构建",
                  keywords: ["already exists in file system", "Could not resolve package dependencies", "org.swift.swiftpm"],
                  cause: "CI 重跑同一个 job 时 SwiftPM 的 binaryTarget 缓存与 workspace-state 不一致（artifacts 清了也没用）。",
                  steps: "删掉 ~/Library/Caches/org.swift.swiftpm 和 build/SourcePackages 后重跑。失败时下载 compile.log 看真正的原因行，别只看 grep 出来的 error: 行。",
                  note: "这是构建环境问题，不影响已经发出的 IPA。",
                  icon: "hammer", color: Color.secondary)
        ]
    }
}
