# SLtool 代码审计报告

- 项目：`/var/minis/SLtool-main`（VERSION 0.6.89，iOS 26，Swift 5 语言模式）
- 审计范围：自有代码 `SLtool/`（Swift 14,380 行 + ObjC 2,663 行）
- 未审计：`Dependencies/`（SideSign / minimuxer / CodeSignKit / ZSign / LiveContainerRuntime，约 2.7 万行 Swift + 大量 ObjC，属于第三方或上游代码）
- 方法：静态审计。环境内没有 Swift / Xcode 工具链，**未编译、未运行**。所有结论都给了文件:行号，可逐条比对；标“需实测”的条目建议在真机或 `swiftc -typecheck` 下确认。

## 结论速览

| 级别 | 数量 | 性质 |
|---|---|---|
| P0 | 3 | 编译/逻辑错误、不可逆破坏用户资产、一次性丢数据 |
| P1 | 10 | 关键功能失效、必现卡顿、并发装坏包、凭据暴露 |
| P2 | 20+ | 隐患、体验缺陷、错误信息误导 |

整体评价：**这份代码的工程素养明显高于同类自签工具**——注释写清了几乎每个反直觉决策的原因，有降级策略、有兜底清理、有中文可读化错误。问题不是“随手写的脏代码”，而是集中在三个系统性缺陷上：

1. **顺序错位**：变量在错误的时间点取值、状态在被使用之后才置位、准备动作排在消费动作之后。这类 bug 不报错，只让“设计好的逻辑”静默失效。
2. **`try?` 抹掉了“失败”与“空”的区别**：请求失败退化成空数组，然后按“确实是空”的分支走，而这个分支往往带破坏性动作（吊销证书、改包名、清记录）。
3. **单例 + 布尔标志当互斥锁**：`running` / `activeTask` / `importing` 都只是给 UI 看的状态，不是锁。

---

## P0

### P0-1 `refreshAll(includeSelf:)` 形参被同名 `let` 重声明 —— 编译错误 + 参数永久失效

- 位置：`App/AppModel.swift:879`（签名）、`:886`（`let includeSelf = installed.contains { $0.isCurrentApp }`）
- 原因：函数体顶层又声明了一个 `includeSelf`。Swift 的参数与函数体处于同一作用域，**不允许**同名重声明（`invalid redeclaration of 'x'`），这一行应当直接编译失败。
- 即便某些编译器版本放行，逻辑上形参也彻底失效：`installed` 里永远有一条 `isSelf == true` 的记录（`registerSelf()` 保证），局部变量恒为 `true`。
- 触发：快捷指令 / Siri 把「包含 SLtool 自身」设为 false（`App/AppIntents.swift:53-61` → `AppModel.refreshAll(includeSelf:)`）时仍然会重签并覆盖安装自身 → 进程被杀重启。
- 修复：
```swift
func refreshAll(includeSelf includeSelfParam: Bool = true) async {
    ...
    let targets = installed.filter { !$0.isCurrentApp && !$0.ipaFile.isEmpty }
    let hasSelf = installed.contains { $0.isCurrentApp }
    let includeSelf = includeSelfParam && hasSelf
```
- 复核：`swiftc -typecheck App/AppModel.swift`（需要 mock 依赖）或看 CI 是否红。注：我用脚本扫过全仓，这种“形参被同名局部变量遮蔽”只此一处，更像一次性笔误而不是风格。

### P0-2 `CertificateService.ensure`：一次网络失败 = 吊销整个团队的证书（不可逆）

- 位置：`Core/Certificates/CertificateService.swift:55`、`:69-78`、`:81-85`
- 原因：
```swift
let portalCertificates = (try? await portal.fetchCertificates(for: team, session: session)) ?? []   // :55
if let match = Self.match(cached: cached, in: portalCertificates) { ... return cached }
LogStore.shared.warn("本地证书 \(cached.serial) 不在门户列表中……")                                 // :69
needsNewCertificate = true
...
let existing = (try? await portal.fetchCertificates(for: team, session: session)) ?? []              // :81
for cert in existing where cert.identifier != nil {
    _ = try? await portal.revokeCertificate(cert, for: team, session: session)                      // :85
}
let keyStore = try await portal.addCertificate(machineName: "SLtool", ...)                          // 网络仍坏 → 抛错
```
  请求失败退化成 `[]`，与“证书确实被吊销”无法区分；随后**无条件吊销该团队里所有证书**（包括 Xcode 自己创建的那张），再新建。新建大概率同样失败，于是用户既没有旧证书也没有新证书。
- 触发：登录态还在、网络/门户抖动（地铁、5xx、Anisette 异常）时点刷新或重签。后果：团队原有证书全部作废，已装应用的描述文件下次续期必须重建；付费账号还会废掉 Xcode 的证书。**这是全项目唯一会不可逆破坏用户资产的地方。**
- 修复：拿不到列表就抛错并中止；吊销按 `machineName == "SLtool"` 过滤；`forceNew` 时也只吊销本工具创建的。
```swift
let portalCertificates: [X509Certificate]
do { portalCertificates = try await portal.fetchCertificates(for: team, session: session) }
catch { throw SLToolError.message("无法确认证书状态：\(error.localizedDescription)") }
```
- 相关：`storeKey = "certificate"` 是全局单键（`:9`），切团队会覆盖记录，切回来又会走一次“重建+吊销”，每切一次烧一次证书。建议键改成 `certificate.<teamID>`。

### P0-3 `Store.read` 解码失败被静默当成空数据，随后同一启动内被覆盖 —— 安装记录一次性清空

- 位置：`Services/Storage/Store.swift:13-18`；`App/AppModel.swift:207-209`、`:215`（`registerSelf()`）、`:379-383`（`persist()`）
- 原因：
```swift
// Store.read：文件缺失、文件损坏、字段不兼容，统一 return nil，且不打日志
guard let data = try? Data(contentsOf: url(for: name)) else { return nil }
return try? JSONDecoder.sl.decode(type, from: data)

// AppModel.load
installed = store.read([InstalledApp].self, from: "apps") ?? []
...
registerSelf()        // 内部 append 自身记录后立即 persist()
```
  `InstalledApp` 的 `bundleIdentifier / name / version / buildVersion / installedAt / expiresAt / ipaFile / profileUUID / appIDIdentifier` 全是**非可选、无默认值**字段（合成 `init(from:)` 不做缺字段兜底），而同结构的 `profileData / extensionProfiles / isSelf / isDeactivated / manualProfile` 都带默认值并注明“老记录没有这个字段”——说明这些字段历史上一直在追加。只要有一条旧记录缺新字段，整个数组解码失败 → 变成 `[]` → `registerSelf()` 把“只有自身一条”的数组**原子写回** `apps.json`，旧数据彻底丢失且无备份。`AccountState`、`Settings` 同理（后者是静默重置设置）。
- 修复：解码失败要记日志、把坏文件改名保留、并**禁止**本次启动的 `persist()` 覆盖；同时给 `InstalledApp` 补 `decodeIfPresent ?? 默认值`。
- 这是“会不会一夜之间丢掉全部安装记录”的单点，修复成本很低。

---

## P1

### P1-1 自身更新包只做子串校验、不验签、允许 http

- `Core/Install/InstallPipeline.swift:204`：`let isSelf = bundleID.contains("com.hoko20.SLtool") && current.contains(...)`
  → `com.evil.com.hoko20.SLtool`、`xcom.hoko20.SLtool` 全部通过；后续只检查 `CFBundleExecutable` 文件存在（`:208-212`），不校验签名/TeamID/版本号。
- `download()`（`:164-186`）不限制 scheme，`http://` 也接受（Info.plist 里 `NSAllowsArbitraryLoads = true`）。
- 叠加：`settings.json` 在备份列表里（`Core/Backup/BackupService.swift:34`），导入他人备份即可写回 `selfUpdateURL`。于是“点一次续签自身”= 用当前账号证书重签并覆盖安装任意 IPA，继承本机配对、会话、Keychain。
- 修复：强制 https；标识用分段精确比较（`==` / `hasPrefix(baseID + ".")` / `hasSuffix("." + baseID)`）；再校验 TeamIdentifier 与版本号递增。

### P1-2 只要 IPA 带扩展，就永远命中不了“本地复用描述文件”，每天刷新都在删建 profile

- `Core/Install/InstallPipeline.swift:723-747`：`valid(_:)` 闭包固定用主 app 的 `expectedBundleID` 校验（`:733`），扩展那份也走同一个闭包（`:742-743`）。扩展 profile 的 `bundleIdentifier` 永远是扩展自己的 ID，不可能相等 → **函数必然返回 nil**。
- 后果：`:340-351` 承诺的“命中本地描述文件，本次刷新不联网”对带扩展的应用是死代码；每次刷新都要全量列 profile、下载解析、删除不匹配的再新建——这正是 1100 / 限流的主要来源，也反复消耗免费账号的描述文件额度。
- 修复：`valid(_ data: Data?, expected: String)`，扩展传 `ext.bundleIdentifier`；并加“扩展数量与上次一致”校验，防止新增扩展拿错位。

### P1-3 扩展改名的基准变量取错 + 对齐排在申请描述文件之后

- `:299` 取到改写前的 `originalID`，但只用于日志；`:311-318` 已把主 app 改成 `targetID` 并重建 `bundle`；到 `:359` 再取 `let originalMainID = bundle.bundleIdentifier`（此时已是新 ID），于是 `:397` 的
  `ext.bundleIdentifier.replacingOccurrences(of: originalMainID, with: finalMainID)` 是**空操作**。
- 同时 `alignEmbeddedExtensionIdentifiers(in:)` 在 `:477-483`，晚于描述文件申请（`:428-471`）。真改了 ID 的那天，扩展手里会没有匹配的 profile，而 SideSign 找不到精确匹配会静默回落到 `profiles.first` → 扩展被塞进主 app 的 entitlements → installd 报 `application-identifier entitlement does not match`。
- 目前被默认值掩盖：`settings.stripExtensions` 默认 `true`（`Models.swift:122`），扩展被整体删掉。用户一旦为了保留小组件关掉它就会命中。

### P1-4 用错误文本当业务码：一次 5xx 就能把包名改掉、白烧一个 App ID

- `Core/Signing/ProvisioningService.swift:131-132`：`text.contains("9401") || text.localizedCaseInsensitiveContains("is not available")`。Apple 的 503/维护提示里同样含 “not available”。
- 命中后 `ensureAppIDWithFallback`（`:57-85`）会真的创建 `com.foo.App.pjp25lqzx9` 这类随机后缀 App ID 并让流水线改名安装；或抛 `bundleIDOccupied` 引导用户“改用团队 ID”，包名被永久改掉。
- 同一文件的 `:112-117` 还有一处同类问题：`devices = (try? await portal.fetchDevices(...)) ?? []`，网络失败会报“设备注册失败：名额可能已满（免费账号每年 10 台）”——把网络故障说成账号满额，排查方向完全跑偏。

### P1-5 安装/刷新没有互斥，`isBusy` 比真正的忙碌晚数秒

- `App/AppModel.swift:198`：`var isBusy: Bool { pipeline.running }`，而 `running = true` 发生在 `InstallPipeline.perform`（`Core/Install/InstallPipeline.swift:246`）。
- `install()` 先 `await PipelineIO.copy(...)`（`:67`，大 IPA 几十秒）才进 `perform`；这段时间 `isBusy == false`，所有 `disabled(model.isBusy)` 都是放行的。
- 各入口（`install` `:784`、`refresh` `:846`、`refreshSelf` `:1006`、`resign` `:1271`、`reinstallFromCache` `:1380`）都无条件覆写 `activeTask`，没有 `guard`。
- `stagingRoot(for:)` 只按 bundleID 分目录（`:584-588`），同 App 两个任务并行会读写同一份 `Payload`，失败分支 `:541-543` 还会把另一个任务正在用的暂存目录整棵删掉。
- 修复：`perform` 入口 `guard !running else { throw ... }`，`running` 提前到 `install()` 开头；`AppModel` 加 `busyApps: Set<String>` 与 `guard activeTask == nil`；staging 目录带任务 UUID。

### P1-6 主线程重活（六处）：打开即卡、watchdog 有杀进程先例

| 位置 | 问题 |
|---|---|
| `Features/Settings/CacheView.swift:14,18,113` + `App/AppModel.swift:1673-1689` | `totalBytes` / `selectedBytes` / 每行大小都在 `body` 里调 `AppPaths.sizeOfDirectory`（`FileManager.enumerator` 递归）。一次渲染走 12 遍几 GB 目录；而 `refreshCacheSize()` 后台算好的结果被绕过 |
| `Core/Container/ContainerManager.swift:230-240` | `clearApplicationData` 在 `@MainActor` 上逐项 `removeItem` 整个数据容器，几万文件 |
| `Features/Container/SLModulesView.swift:629-669` | `install` 里 `fm.copyItem` 同步复制整个 `.framework`；`:407-435` `reload()` 每次开关都递归扫；`:148` body 内 `moduleCount(in:)` 每帧扫目录 |
| `Features/MyApps/MyAppsView.swift:294` | 选完 IPA 后 `InstallPipeline.extensionCount(inIPA:)` 在 MainActor 上遍历 zip 全部 entry |
| `Features/Settings/CertificateView.swift:228-278` | `exportBundle()` 是**同步**函数，`defer { exportingBundle = false }` 在同一帧执行 → “打包中”永远看不到、`.disabled` 拦不住连点；`zipItem` 在主线程 |
| `Features/Container/ContainerView.swift:71-73 / 434-438` | `hostIdentityMatch` 失败路径不缓存，每帧重解 p12 / 验签宿主可执行文件 |

### P1-7 容器“启动失败 → 查看详情与诊断”永远是空白

- `Features/Container/ContainerView.swift:330-336`：`onDetail` 先把 `self.error = nil` 再延时 0.25s 打开详情页；详情页 `:671` 读的正是同一个 `error`（`Text(error ?? "")`），`:741` 写诊断文件也是 `error ?? ""`。
- 结果：错误原文、复制按钮、`ShareLink` 分享的诊断 txt 全空——排障功能整体失效，还会让用户误以为“没有报错”。
- 修复：把“错误正文”与“是否展示弹窗”拆成两个状态（`errorBody` 永不清空）。

### P1-8 模块开关是单向门：关掉后从列表消失，无法再打开

- `Features/Container/SLModulesView.swift:496`：`collect()` 在所有作用域都 `if name.hasSuffix(ModuleItem.disabledSuffix) { continue }`；而 `setGlobalEnabled(false)`（`:526-541`）正是把文件改名成 `X.dylib.disabled`。
- 于是关一个模块 = 它从 UI 上消失，`displayName` 去后缀逻辑（`:86-88`）成死代码，`:509-510` 的 `enabled` 恒为 true。用户只能去「文件」App 手工改名恢复。
- 修复：只在 App 作用域隐藏 `.disabled`，全局作用域保留并置灰显示 + 可恢复。

### P1-9 账号授权文件：明文会话令牌落 Documents，且开着文件共享、登出不删

- `Core/Auth/AccountArchive.swift:76-78`、`:102-121`：`authToken` / `dsid` / `machinePassword` / Anisette 全套明文 JSON，写进 `Documents/SLtool-账号授权.json`；`SLtool/Resources/Info.plist` 里 `UIFileSharingEnabled` 与 `LSSupportsOpeningDocumentsInPlace` 均为 true。
- 自动写入：每次续期都会 `syncArchive()`（`App/AppModel.swift:674-679`、`:1197`）；而 `signOut()`（`:747-764`）没有删除它，重启时 `load()` 发现 `account == nil` 又会从授权文件恢复登录态 → “退出登录 → 重启 → 又登录了”。用户准备卖机/送修时尤其危险。
- 另外该文件用 `.completeFileProtection` 写盘，恰好踩了 `Store.swift:28-31` 注释里已经总结过的坑：锁屏时写 EPERM → 返回 false → 调用方忽略 → 授权文件长期是旧令牌。
- 建议：只在用户点“导出”时写；`signOut` 一并删除；敏感字段进 Keychain；至少改 `UntilFirstUserAuthentication`。

### P1-10 “从 IPA 重装”的目标可能被 sheet 关闭回调提前清空 → 静默变成全新安装

- `Features/MyApps/MyAppsView.swift:106-107`（sheet 的 binding setter 里 `replaceTarget = nil`）、`:563-566`（`replaceTarget = app; sheet = .picker`）、`:285-290`（`sheet = .none` 之后才读 `replaceTarget`）。
- 选完文件后若 SwiftUI 先以 `false` 写回 binding，`replaceTarget` 已被清空，`prepareInstall` 走 `model.install(ipa:)`：弹“标识已被占用”、产生第二条记录、或白占一个 App ID。
- 修复：选文件回调里先取快照再清状态，`prepareInstall(url, reinstallTarget:)` 显式传参；binding setter 不再顺手清 `replaceTarget`。

---

## P2 清单（按主题）

**安装链路**
- `InstallPipeline:499` 把签好的整个 IPA `readData` 进内存再传给 `sendIpaAfc`，1–2 GB 游戏包会 OOM；磁盘同时有原包 / 缓存 / 解包 / signed 四份。建议流式。
- `:527-536` 自身续签的“2.5s 后回桌面”计时从创建 Task 开始，而不是上传之后；几十 MB 包上传普遍超 2.5s，会在上传途中把进程挂起，且失败分支不取消。
- `:539-556` `CancellationError` 被当普通失败：弹 “Swift.CancellationError error 1”，还顺手删掉暂存目录。
- `:284-289` `stripExtensions` 对自身签名同样生效，将来嵌入 `LiveProcess.appex` 后每次续签自身都会把扩展删掉。
- `:65-79` 每次安装用新 UUID 做缓存名，旧 `ipaFile` 变孤儿永不删除。
- `:433-440` 手动 profile 解析失败/不匹配时静默忽略；通配 profile 会被同时分配给主 app 和所有扩展；`appIDIdentifier` 被写成 bundle id。
- `ProvisioningService:38-54` `ensureAppGroup` 吞掉失败却返回成功，上层日志照样写“App Group 就绪”。

**状态机 / 持久化**
- `AppModel:1138-1150` `operationAccount` 换发 anisette 后不 `persist()` → 每次操作都多一次请求，授权文件里的 anisette 永远滞后。
- `AppModel:1191-1200` `applySession` 用旧快照写回 `self.account`，会静默回滚几秒前用户刚切过的团队。
- `AppModel:879-915` `refreshAll` 结尾无 `defer` 复位 `bulkTotal`，一旦提前跳出，刷新按钮永久禁用（只能重启）。
- `AppModel:217-223 / 278-312` 自身 bundleID 变化后（首次对齐、开团队后缀）会产生第二张 `isSelf` 幽灵卡片。
- `AppModel:546-559` 自动维护的 60s 节流被 `onAppear` 的 `force: true` 绕过，没有“本次启动只做一次”的闩锁。
- `AppModel:1601-1611` `refreshCacheSize()` 无去重，批量刷新 6 个应用 = 6 个并发全量扫描。
- `AppModel:1699` 清日志后又写一条“已清理”，`log.json` 0.4s 后重建，缓存页永远显示非 0。
- `LogStore:86-93` `clear()` 与在途落盘竞争，已开始执行的 work item 会把旧快照写回（“清掉的日志重启又回来”）。
- `Store.write` 失败只写日志、无返回值；`AppPaths.prepare()` 失败被 `_ =` 丢弃。
- `RootView:63-66` `.task(id: banner)` 无条件 `banner = nil`，会提前清掉下一条新提示。
- `RootView:84-87` 从“文件”用 SLtool 打开 IPA 时若不切到“我的应用”页签，`MyAppsView` 的 `onChange` 收不到 → 导入静默丢失。
- `RootView:79-82` 进入 `.background` 不取消任何自动任务；全工程无 `beginBackgroundTask`——自签工具最怕的“装自己装一半被挂起”没有任何保护。
- `AppIntents:10-14` “续签全部”起个自由 Task 就回成功；`:26-29` `Int()` 截断使“过期不到一天”算成 0 天，自动化 `< 0` 条件失效。

**界面**
- `SLModulesView:413-421` `.framework` 被当成“自定义文件夹”列出；`:192-197` 用 `displayName.count` 做 `dropLast` 算目录前缀，遇到组合字符/emoji 会切错位置并把文件移进错误目录。
- `CertificateView:288-293` 无 CMS 证书链时仅比 teamID 就显示“身份已对齐”，与容器页“无法做身份比对”互相矛盾。
- 5 处确认弹窗仍挂在 `List.overlay` 上（`SettingsView:33-45`、`MyAppsView:110-153`、`CertificateView:63`、`CacheView:141-156`），正是 `ContainerView:295-320` 注释里记录的“看得见点不动”。
- 不可逆操作缺二次确认：`QuotaView:48-54` 删 App ID（还用了项目注释里明确禁止的 destructive 全滑）、`AccountCredentialsView:116-125/155-166` 删授权文件与密码、`LogsView:76-79` 清空日志。
- `AccountCredentialsView:136-142` 一键把明文令牌（含 `machinePassword`）放进系统剪贴板。
- `SignInView` 无 `.interactiveDismissDisabled(vm.loading)`，等验证码时下滑关闭会让 2FA continuation 悬空。
- `MyAppsView:94-96` 同一个应用第二次点“应用信息”无反应（`infoApp` 未清空，`onChange` 不触发）。
- `DocumentPicker.swift:48` 取消回调空实现，各调用点取消后绑定仍为 true，`replaceTarget` 残留。
- 13 处 `DateFormatter` 未设 `locale` / `calendar`（`AppModel:938`、`MyAppsView:190`、`LogsView:172`…），佛历/和历设备上年份会显示错。

---

## 建议的修复顺序（收益/成本比）

1. **`CertificateService.ensure`（P0-2）** —— 唯一会不可逆毁掉用户证书的地方，十几行改动。
2. **`Store.read` + `load()`（P0-3）** —— 决定会不会丢全部安装记录，加日志 + 备份 + 禁止覆盖即可。
3. **`refreshAll` 那行重声明（P0-1）** —— 一行改动，顺便确认 CI 是否真的在编译这份代码。
4. **`ContainerView` 错误正文（P1-7）** —— 三行改动，让排障功能从“完全失效”变成可用。
5. **主线程重活（P1-6）** —— 先做 CacheView（改成只读后台发布值）和 `clearApplicationData`（挪 detached），这两处是“打开就卡死 / 确认后冻结十几秒”的直接来源。
6. **互斥（P1-5）** —— `guard !running` + `busyApps`，一次消掉并发装坏包、任务卡串台。
7. **`reusableProfiles` 扩展 ID（P1-2）** —— 直接减少每天的 Apple 请求数，缓解 1100。
8. **授权文件与登出（P1-9）** —— `signOut` 删除授权文件 + 改文件保护等级，成本低、风险高。

## 附录：容器数据目录（补审）

### [P1] 「清空容器应用副本」不删 guest 数据，数据变成不可达的孤儿

- `Core/Container/ContainerManager.swift:540-550`：`removeAll()` 只删 `AppPaths.container`（`Documents/Apps`），`dataRoot = Documents/Data/Application/<LCDataUUID>`（`:85-88`）原封不动。
- 但记录已经被 `apps.removeAll()` + `save()` 清掉，UI 上再也没有入口能删这些目录；用户重新导入同一 App 时会由 `ensureDataContainer` 生成新 UUID，旧数据永久占用（聊天记录、图片缓存往往才是体积主体）。
- 后果：缓存页显示“已释放 X MB”，实际大头还在；用户反复清、空间不见少。

### [P2] 「清空应用数据」把全部失败当成功

- `:230-240`：逐项 `try? fm.removeItem(at: item)`，随后**无条件** `LogStore.info("已清空 \(app.name) 的容器数据（\(items.count) 项）")`。
- IPA 解包后有 0444 目录、运行期写过不可变标记时（同文件 `deleteDirectory` 的注释自己也提到这一点），全部删除失败也照样报“已清空 N 项”。用户看到成功、重开数据还在。

### [P2] `dataDirectory(for:)` 读的时候顺手造目录，导致“还没有数据容器”永远不成立

- `:212-226`：UUID 存在但目录不存在时会 `createDirectory`，于是 `clearApplicationData` 的 `guard let dir = dataDirectory(for: app)` 永远通过，删一个空目录后报“已清空 0 项”；首次点开“数据文件夹”也会凭空造出一个空目录，把用户误导成“确实有数据”。
- 建议拆成 `existingDataDirectory`（只查不建，供清空/浏览用）与 `dataDirectoryCreatingIfNeeded`（仅供启动 guest 用）。

### [P2] `LCAppInfo.plist` 非原子写 + 吞错，写坏就等于丢数据容器

- `Core/Container/ContainerSigner.swift:415-419`：`try? data.write(to: url)`（对照 `AppTweakStore.swift:93` 用的是 `atomically: true`）。签名成功、批量 `invalidateAll`（`:324-336`）都会写它。
- 写到一半被系统杀掉/磁盘满 → plist 截断 → `readAppInfo` 返回 `[:]` → `LCDataUUID` 与 `LCTweakFolder` 一起消失：下次覆盖导入静默换新数据容器（用户看到“数据没了”），插件静默失效。
- 修复：`options: .atomic`，失败不要静默（至少 warn）。

### [P2] `folder` / `dataUUID` 未做路径校验

- `containerDirectory(for:)`（`:206-208`）直接 `appendingPathComponent(app.folder)`，`dataDirectory`（`:221`）直接拼 `uuid`；记录里若出现 `..` 或 `/`，`remove` / `clearApplicationData` 会操作 `Documents/Apps` 或 `Documents/Data/Application` 之外的位置。
- 现实风险低：容器记录存在 `Application Support/SLtool/container*.json`，且备份包（`BackupManifest` 只有 `InstalledApp`）不含容器记录，正常路径无法注入。属于“记录损坏/被越狱环境篡改”的纵深防御。
- 建议统一 `guard !folder.contains("..") && !folder.contains("/")` + `standardizedFileURL` 前缀校验，`dataUUID` 加 `UUID(uuidString:) != nil`。

---

## 需要实测确认的项

- P0-1 的编译性质（`swiftc` / CI）。
- `InstallPipeline` 与 `DeviceService` 的真实时序（自身续签 2.5s 挂起）——需真机日志。
- 各 `Task.detached` 在 Swift 5 minimal 并发下的警告情况（当前能编，但升级 Swift 6 会一次性爆）。
