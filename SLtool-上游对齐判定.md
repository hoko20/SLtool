# SLtool 与上游 LiveContainer 的"对齐"怎么判定

> 本文给出可复核的判定方法，不依赖口头保证。
> 配套脚本：`tools/compare_upstream.py`

## 1. "对齐"分三层，不能混为一谈

| 层次 | 含义 | 怎么验证 |
|---|---|---|
| 结构对齐 | 窗口/场景/装饰三层结构、API 调用顺序与上游一致 | 逐文件 diff + API 出现次数对比 |
| 权限对齐 | 宿主与 appex 拿到同一 App Group | 读 isideload 源码 + 二进制 entitlements |
| 行为对齐 | 真机上不白屏、图标不消失、能缩放 | 只能真机测试，前两层推不出这一层 |

**关键教训（0.6.151）**：权限对齐被错误当成了行为对齐的依据，删掉运行时补偿后真机复现白屏。
这三层必须逐层验证，不能跨层推断。

## 2. 结构对齐：用脚本复核

上游参考文件已固化在 `tools/upstream_reference/`（含 AGPL 许可证），直接运行：

```sh
python tools/compare_upstream.py
```

或指向自己解压的上游目录复核：

```sh
python tools/compare_upstream.py /path/to/LiveContainerSwiftUI/MultitaskSupport
```

脚本输出每个关键 API 在两边的出现次数，`<<<` 标记表示"一边有一边没有"。

### 当前结果（0.6.153 基准）

AppScene 层：

| key | 上游 | SLtool | 判定 |
|---|---|---|---|
| foreground | 3 | 10 | 相同（SLtool 多出的都是补偿调用） |
| deactivationReasons | 1 | 4 | 相同（本次修复后初始 block 已含） |
| configureParameters | 1 | 1 | 对齐 |
| updateSettingsWithBlock | 6 | 5 | 架构差异 |
| _registerSettingsDiffActionArray | 1 | 1 | 对齐 |
| handleForPredicate | 1 | 2 | 对齐（SLtool 多处重试） |
| registerProcessForAuditToken | 1 | 1 | 对齐 |
| getpgid | 1 | 2 | 相同（判活） |
| createSceneWithDefinition | 1 | 0 | **架构差异**：上游 legacy 路径，SLtool 只走 hosting |
| beginExtensionRequest | 1 | 0 | **架构差异**：SLtool 拆到 LiveProcessLauncher |

Decorated 层：

| key | 上游 | SLtool | 判定 |
|---|---|---|---|
| deactivate | 1 | 1 | 对齐 |
| hostDidBecomeActive | 0 | 4 | **补偿差异**：SLtool 独有的前台补偿 |

`createSceneWithDefinition` 和 `beginExtensionRequest` 是架构拆分导致的，属于预期差异，不是遗漏。
`hostDidBecomeActive` 是 SLtool 多出的补偿，属于"待对齐项"。

0.6.158 修正：`forceForeground` 里对私有 `FBScene.updateSettingsWithBlock:` 与
`deactivationReasons` setter 的 `respondsToSelector` 守卫会让调用静默跳过，
0.8/2/4s 与 1s 强拉全为空转。现在改为上游 `setBackgroundNotificationEnabled:NO`
同款直写：`scene.updateSettingsWithBlock { foreground=YES; deactivationReasons=0 }`。
本地完整上游路径：`C:\Users\Administrator\Desktop\全新版本\LiveContainer-main (1)\LiveContainer-main\LiveContainerSwiftUI\MultitaskSupport`。

### 0.6.160+：按用户要求完全对齐，删除全部自创补丁

逐行读完上游 `AppSceneViewController.m`（421 行）后确认了一个决定性事实：

**上游 `setBackgroundNotificationEnabled:` 全仓库只在 `PiPManager.m:105/122` 调用
（进出画中画），普通窗口打开/最小化/缩放一次都不调。** 那句
`foreground=YES; deactivationReasons=0` 是 PiP 回归修复，不是常规前台保活。
上游 `configureParameters` 的初始 settings 里**也没有** `deactivationReasons=0`。

因此 SLtool 之前加的这一整套都是上游没有的自创逻辑，已在 0.6.160 全部删除：

| 删除项 | 上游对应事实 |
|---|---|
| `forceForeground` + 0.35/0.8/2/4s 强拉 + 1s watchdog | 上游无，只在 PiP 写一次 |
| `kill(pid,0) || getpgid` 双判活 | 上游 `isAppRunning` 只有 `getpgid(pid)>0` 一行 |
| `handleForPredicate` 12 次重试 | 上游无重试 |
| `appTerminationCleanUpReason:` + 5 档 reason | 上游只有 `appTerminationCleanUp` |
| `terminate` 的 3.5s 兜底清理 | 上游 terminate 只有 SIGTERM + 3s SIGKILL |
| 初始 `deactivationReasons=0` | 上游初始 settings 不写 |
| `SLSceneTrace` / `SLSemanticTrace` 写 trace 文件 | 上游无 |
| `hostDidBecomeActive` + DidBecomeActive/WillEnterForeground 观察 | 上游无 |
| `LCBootstrap` 的 `G 1` 后台标记 + 2s 心跳 | 上游 `jumping to main` 前无任何 observer |

**保留的架构差异（不是补丁，删了会启动失败）**：
- `beginExtensionRequest` 拆到 `LiveProcessLauncher` + `PKHost/XPC` 回退：
  真机日志证明 NSExtension 两次返回 nil，靠 XPC 回退才拿到 PID。删掉 = 完全打不开。
- `objc_msgSend`/KVC 占位实现：SLtool 不链接 FrontBoard/RBS 私有框架，上游直接引用。

## 3. 哪些差异是"补丁"，哪些是"架构差异"

| 差异项 | 类型 | 能否去掉 |
|---|---|---|
| `createSceneWithDefinition` 缺失 | 架构差异（只走 hosting 路径） | 不需要，上游只在 iOS 17 以下用 |
| `beginExtensionRequest` 缺失 | 架构差异（拆到 LiveProcessLauncher） | 不能，这是启动链 |
| `hostDidBecomeActive` 4 处 | 补偿补丁 | 真机确认稳定后可去 |
| foregroundGuard 1s watchdog | 补偿补丁 | 真机确认稳定后可去 |
| 0.8/2/4s 定时强拉 | 补偿补丁 | 真机确认稳定后可去 |
| dock 连续 3 次判死 | 补偿补丁 | 真机确认稳定后可去 |
| 初始 deactivationReasons=0 | 根因修复 | 不能，这是本次补的对齐项 |
| forceForeground 的 respondsToSelector 守卫 | 实现缺陷 | 已删（0.6.158），改为上游同款直接调用 |

## 4. 判定"可以对标上游删补丁"的检查清单

必须**全部满足**才能动手删，缺一条就不要删：

1. **权限层**：`grab entitlements` 确认 host 与 appex 的 `com.apple.security.application-groups` 一致
   - SLtool 自身自签/续签时用同一张证书的 TEAMID 关联 App Group（见 `SLtool-签名与容器关系.md`）
2. **初始设置层**：场景初始 parameters 里 `foreground=YES` 与 `deactivationReasons=0` 同时存在
   - 本次 0.6.153 已补上
3. **真机行为层**：连续 3 次打开多任务窗口，观察 10 秒
   - 窗口不变白
   - 快捷图标不消失
   - 缩放正常
4. **日志层**：`sl-multitask-trace.log` 里没有 `scene 事件检测到 deactivation，立即拉回前台` 这条
   - 有这条说明系统仍在覆写 foreground，补丁不能删

第 4 条是最硬的判据——它直接证明"初始设置生效了，系统没再推 deactivation"。

## 5. 对齐操作的正确顺序

```
当前状态（补丁全在，根因已补）
    ↓
0.6.153 真机验证：白屏/图标/缩放全部正常 + 日志无 deactivation 拉回
    ↓
删掉一组补丁 → 构建 → 真机验证
    ↓
正常 → 继续删下一组        异常 → 回滚这一组，保留其余
    ↓
全部删完 = 与上游行为对齐
```

一次只删一组，不要像 0.6.151 那样一次性全删——那样出问题无法定位是哪一组导致的。

## 6. 每次删补丁后的复核命令

```sh
# 1. 确认补丁确实被删掉
grep -rn "foregroundGuard\|startForegroundGuard\|deadStreak\|0\.35 \* NSEC_PER_SEC\|@0\.8" \
  SLtool/Core/ContainerRuntime/ SLtool/Features/Container/

# 2. 确认根因修复还在（不能删）
grep -n "setDeactivationReasons" SLtool/Core/ContainerRuntime/SLAppSceneViewController.m

# 3. 跑结构对比
python tools/compare_upstream.py

# 4. 推构建，真机按第 4 节清单验证
```

## 7. 源码位置

| 内容 | 路径 |
|---|---|
| 上游 AppScene | `tools/upstream_reference/AppSceneViewController.m` |
| 上游 Decorated | `tools/upstream_reference/DecoratedAppSceneViewController.m` |
| 上游许可证 | `tools/upstream_reference/UPSTREAM_LICENSE`（AGPL-3.0） |
| SLtool AppScene | `SLtool/Core/ContainerRuntime/SLAppSceneViewController.m` |
| SLtool Decorated | `SLtool/Core/ContainerRuntime/SLDecoratedAppSceneViewController.m` |
| 对比脚本 | `tools/compare_upstream.py` |
| 签名关系 | `SLtool-签名与容器关系.md` |

## 8. 0.6.159 崩溃日志实证：白屏根因在 appex 构建设置，不在宿主场景层

用户提供的 `LiveProcess` 崩溃日志（2026-12-04 15:13:15，0.6.159 build 329，
incident `86CEF37A-874E-4708-86BE-A53E039A2C84`）证明 guest 进程在入口之前就死了：

| 字段 | 值 | 含义 |
|---|---|---|
| `exception` | `EXC_BREAKPOINT` / `SIGTRAP`, `brk 1` | libxpc 主动 trap，不是 Jetsam、不是宿主 kill |
| `procLaunch` → `procExit` | `15:13:15.0394` → `15:13:15.0779` | 约 38ms 内退出（不是"进后台后被杀"） |
| 崩溃帧 | `_xpc_objc_uimain` + 184 (libxpc) | XPC 准备 UIApplication run loop 时失败 |
| `asi` | `Service specifies UIApplicationMain() for run loop but does not have symbol.` | 主可执行文件里找不到 `UIApplicationMain` |
| 栈底 | `start` → `NSExtensionMain`(LiveProcess) → `NSExtensionMain`(Foundation) → `EXExtensionMain` → `NSXPCListener resume` → `xpc_main` | SLtool 的 `NSExtensionMain` 已执行，`dlsym(RTLD_NEXT)` 成功，死在原实现的 XPC 启动阶段 |

### 上游依据

上游 `LiveContainer.xcodeproj` 的 LiveProcess target，Debug (`E1292AF5`) 与
Release (`E1292AF6`) **都显式写了**：

```
DEAD_CODE_STRIPPING = NO;
```

SLtool 的 `project.yml` 中 `LiveProcessExtension` 原本没有这一项，Release 默认 YES。
`main.m:116` 的假 `UIApplicationMain` 没有任何静态引用（只有 libxpc 运行时 dlsym），
因此被链接器 dead-strip。而两边 Info.plist 完全一致的
`XPCService / ServiceType = Application` 要求 `UIApplicationMain` run loop，
libxpc 找不到符号就执行 `brk 1`。

### 修复

- `project.yml`：给 `LiveProcessExtension` 补 `DEAD_CODE_STRIPPING: NO`，与上游两个 config 一致。
- `.github/workflows/build.yml`：编译后核查 LiveProcess 二进制中 `UIApplicationMain` 符号，
  缺失即构建失败，防止回归。

这不是新增运行时逻辑，只是补上上游已有的构建设置。宿主场景层此前所有补偿到此都不再是
白屏的解释项——guest 根本没活到场景创建。之前 `sl-guest.log` 末尾的 `G 1` 属于
另一条启动路径（XPC/PKHost 回退成功后的后台事件），不能用来否定这个入口级崩溃。

## 9. 0.6.164 日志实证：入口已通，卡点后移到 JITLess mmap 改道

0.6.164 的 `sl-multitask-trace.log`（17:30:42 / 17:31:00 两次）行为与之前所有版本不同：

| 时间 | NSExtension | 后续 |
|---|---|---|
| 17:30:42.87 | 第一次成功 `pid=815` | 0.22s 后 guest `dlopen` 被沙盒拒绝 |
| 17:31:00 | 第一次成功 `pid=816` | 同样失败 |

```
NSExtension 请求取消：dlopen(.../Documents/Apps/app.lynkai.geocamera/GeoCamera.app/GeoCamera, 0x0109):
  (file system sandbox blocked mmap() of '.../GeoCamera')
```

符号修复生效后 appex 不再在 `_xpc_objc_uimain` 处 `brk 1`，NSExtension 原生路径第一次就成功。
但原生路径下 appex 带沙盒，guest 装在宿主私有容器 `Documents/Apps/`，`dlopen` 的
`PROT_EXEC mmap` 被拒。此前 0.6.159~163 都是 NSExtension 失败两次后回退 PKHost+XPC
（传 `sandbox:nil`），所以从没触发这个限制，表现是"几秒后白屏"；现在变成"**直接**空白"。

上游靠 JITLess 的 `jitless_hook_mmap`（`Dyld.m:624-639`）绕过：把 guest 二进制临时
rename 到 appex 沙盒内的 `$LP_HOME_PATH/Documents/.fdN.dylib` 再映射，映射完改回原名。

### 与上游的实打实差异（已删）

SLtool 的 `jitless_hook_dlopen` 比上游多一段自创提前返回：

```objc
if (!sl_orig_dyld_mmap) {
    NSLog(@"[DyldLVBypass] 找不到 dyld 的 mmap（特征扫描失败），本次不做 JITLess 映射改道");
    return orig_dlopen(path, mode);   // 跳过整个 rename 改道
}
```

上游没有这段。iOS 26.5.2 上特征扫描一旦失手，这段代码就直接放弃改道，
`dlopen` 撞上沙盒——正是 17:30 两次的报错。

### 修复（0.6.165）

- `Dyld.m`：删除上述自创提前返回。忽略 CRLF 后与上游逐行 diff，只剩 include 路径、
  变量名（`sl_orig_dyld_mmap` vs 上游 `orig_dyld_mmap`）和本次新增的诊断埋点。
- 新增 `slGuestJournalWriteInfo(const char *)`：写 `I ` 前缀行，**不覆盖** `gStage`、
  不参与失败判定（ Begin 只解析 `S ` / `X ` / `E ` / `G `）。
- 两处埋点，一次测试即可定性：
  - `I jitless-flags hookDlopen=… certPassword=… sideStore=… sharedBundle=… liveProcess=…`
  - `I jitless-hook dlopen path=… mmap=… hooked=…`

### 测试后如何判读 `sl-guest.log`

| 现象 | 结论 |
|---|---|
| `certPassword=0` | appex 侧读不到证书密码 → `hookDlopen` 必然 0，根因在配置传递 |
| `hookDlopen=0` | JITLess 未启用，退回裸 `dlopen` 撞沙盒 |
| `hookDlopen=1` 且 `mmap=0x0` | dyld mmap 特征扫描失败，需修 `dyld_bypass_validation.m` 特征码 |
| `hookDlopen=1` 且 `mmap=0x…` 仍失败 | 改道本体问题，看 rename / exception handler 是否生效 |

### 0.6.166 修正：原生路径拿不到 journal，改用 notify state

0.6.165 实测证明 `I ` 埋点写不进 `sl-guest.log`：**原生 NSExtension 路径根本不调用
`slGuestJournalBegin/Activate`**（只有 XPC 路径 `LCRunGuestExtension` 和宿主自己调用），
`gJournalFD=-1`，所有 `MarkStage/WriteInfo` 都是空操作。日志里那段完整的
`S boot … G 1` 是上次 XPC 路径成功运行留下的旧记录（BEGIN 时间戳 15:35:42），不是本次。

0.6.166 改用 Darwin notify 的 **state** 通道：appex 侧 `notify_set_state` + `notify_post`，
宿主在 `LiveProcessLauncher.m` 已有的 notify 观察者里 `notify_get_state` 读出写进
`sl-multitask-trace.log`。不依赖 App Group / 文件权限，appex 只要能跑代码就能传值。

三行诊断（trace 里 `appex notify: ... state=N`）：

| 通知名 | state bit 定义 | 判读 |
|---|---|---|
| `...diag.hooks` | bit0=hookDlopen bit1=certPassword bit2=sideStore bit3=sharedBundle bit4=liveProcess bit5=jitEnabled | bit0=0 → JITLess 根本没启用，直接裸 dlopen 撞沙盒；bit1=0 → appex 读不到证书密码是根因 |
| `...diag.dyld` | bit0=到达jitless_hook_dlopen bit1=sl_orig_dyld_mmap找到 bit2=hookedDlopen | 收不到=dlopen 没走 JITLess hook；bit1=0 → dyld mmap 特征扫描失败 |
| `...diag.mmap` | bit0=到达 bit1=PROT_EXEC失败进入改道 bit2=F_GETPATH成功 bit3=rename成功 bit4=二次mmap成功 | bit3=0 → appex 无权 rename 宿主容器文件（security scope 没生效）；bit4=0 → 改名后仍不允许执行映射 |

一次测试看这三行就能定位到具体是哪一环断掉，不需要再猜。

### 0.6.166 实测结果：`diag.hooks state=16` 已定性

实测 trace 只收到一行 `diag.hooks state=16`，`diag.dyld` / `diag.mmap` 完全没出现。
按 bit 定义展开 16 = `1 << 4`：

| bit | 开关 | 值 |
|---|---|---|
| bit0 | hookDlopen | **0** |
| bit1 | certPassword | **0** |
| bit2 | sideStore | 0 |
| bit3 | sharedBundle | 0 |
| bit4 | liveProcess | 1 |
| bit5 | jitEnabled | 0 |

`diag.dyld` / `diag.mmap` 缺失不是新问题，而是 `hookDlopen=0` 的连锁结果——
JITLess hook 根本没安装，`jitless_hook_dlopen` / `jitless_hook_mmap` 永远不会被调用，
所以那两个埋点发不出来。

`hookDlopen` 的计算（LCBootstrap.m:686）只有 certPassword 一项为假：

```
hookDlopen = !isSideStore && !isSharedBundle && certificatePassword && (isLiveProcess || !JIT)
           = 1         && 1            && 0                && 1
```

**根因收敛到：appex 侧 `LCSharedUtils.certificatePassword` 为空。**

密码传递链（跨进程，三处断点）：

1. 宿主 `LiveProcessLauncher` 组装 `userInfo / configuration` 时写
   `certificatePassword: [LCSharedUtils certificatePassword]`
2. appex `main.m:74-78` 从 `appInfo[@"certificatePassword"]` 写入 appex 自己的
   `NSUserDefaults.standardUserDefaults`
3. guest `LCBootstrap` 读 `LCSharedUtils.certificatePassword`
   = `lcSharedDefaults(App Group) → standard → ~/Documents/LCCertificatePassword`

普通启动路径 `ContainerManager.swift:780` 会在 prepare 时调 `setCertificatePassword`，
所以普通启动成功过、宿主确实有密码。**多任务入口 `openInNewWindow`
直接调 `LiveProcessLauncher`，绕过了 `launchGuestAtPath` 的密码硬检查，
但传参本身也在用 `LCSharedUtils certificatePassword`，理论上应该拿到。**

### 0.6.167 修复与双向诊断

- `LiveProcessLauncher.m`：新增 `sl_guestCertificatePassword`，宿主侧把
  `LCSharedUtils` + `~/Documents/LCCertificatePassword` 文件兜底都读一遍，长度写进
  `sl-multitask-trace.log`；三处传参（NSExtension userInfo / XPC configuration /
  回退 configuration）统一走它。
- `main.m`：新增 `diag.pass` 通知，把「appex 实际收到的密码长度」和
  「写入后 `LCSharedUtils certificatePassword` 读到的长度」两个 bit 直接送宿主 trace。
  这条通知在 `LiveProcessMain` 里，Native NSExtension 和 XPC 两条路径都会经过。

判读（trace 三行一起看）：

| trace 行 | 判读 |
|---|---|
| `证书密码读取：LCSharedUtils=0 文件兜底=0` | 宿主根本没密码 → 去「我的」重新登录 Apple ID 导入证书，或先普通启动一次触发 `setCertificatePassword` |
| `证书密码读取：LCSharedUtils=N (N>0)` 但 `diag.pass state=0` | 宿主有密码但没进 appex → 传参链路（NSExtensionItem userInfo）序列化问题 |
| `diag.pass state=1`（bit0=1 bit1=0） | appex 收到密码但 `LCSharedUtils` 读不到 → appex 沙盒 / App Group suite 问题 |
| `diag.pass state=3` 且 `diag.hooks` bit0 仍为 0 | 密码已到位但 hookDlopen 判定有其他分支异常，需再查 `isSideStore/isSharedBundle` |
| `diag.pass state=3` 且 `diag.hooks bit0=1` | 密码链路已修复，JITLess 启用；若仍白屏看 `diag.dyld` / `diag.mmap` 继续定位改道环节 |

### 0.6.167 实测：宿主有密码（24 字节），appex 仍收到 0

新 trace（1796387093 / 1796387107 两次）：

```
1796387093.70 证书密码读取：LCSharedUtils=24          ← 宿主侧密码在，长度 24
1796387093.73 appex notify: ...lp.entry state=0
1796387093.74 NSExtension 成功 pid=947（userInfo 路径）
1796387093.77 appex notify: ...diag.hooks state=16    ← appex 侧 certPassword 仍为 0
```

同时**没有 `diag.pass` 行**。`diag.pass` 埋在 `main.m` 的 `LiveProcessMain` 里，它没出现，
而 `.hooks`（埋在 `LCRunGuestExtension` 里）出现了——说明 appex 实际走的是

```
NSExtensionMain → bootstrap_look_up 成功 → LivePlugInMain → LCRunGuestExtension
```

**不是**原生 `orig_NSExtensionMain → UIApplicationMain → LiveProcessMain`。
宿主 userInfo 里那 24 字节的密码，appex 根本没读，因为那条路径没被执行。

### 根因：`hook_readyPlugIns` 劫持了 NSExtension 原生路径，且配置漏了密码

`NSExtension+GuestHooks.m` 的 `hook_readyPlugIns`（PKHost 路径的 hook）在 NSExtension
启动 appex 的过程中会被 PlugInKit 内部触发，它做两件事：

```objc
[LCLivePlugIn startServer];                       // dispatch_once 注册 bootstrap listener，进程内常驻
LCLivePlugIn* lp = [[LCLivePlugIn alloc] initWithUUID:[plugin uuid]
                                          configuration:prepareGuestPlugInConfig(guestBundle, nil)];
```

1. `startServer` 一旦执行，listener 常驻。之后 appex 的 `NSExtensionMain` 里
   `bootstrap_look_up` 必然成功，于是**永久跳过原生 NSExtensionContext 路径**，
   改走 `LivePlugInMain` 从 XPC 取配置。
2. `prepareGuestPlugInConfig` 组装的 envelope 里**没有 `certificatePassword`**，
   appex 拿到的配置天然无密码 → `hookDlopen=0` → JITLess 不安装 → 沙盒 mmap 被拒。

上游 envelope 也没有这个字段，上游靠 appex 持有宿主 App Group entitlement、
从 shared defaults 隐式读密码。SLtool 的 appex 被重签后普遍不带该 entitlement，
`NSUserDefaults.lcSharedDefaults` 读不到，因此必须显式随配置传递。

### 0.6.168 修复

- `NSExtension+GuestHooks.m`：`prepareGuestPlugInConfig` 的 envelope 增加
  `@"certificatePassword": [LCSharedUtils certificatePassword] ?: @""`。
  该函数在宿主 target 编译执行，宿主侧读到的就是那 24 字节。
- `LCBootstrap.m`：`LCRunGuestExtension` 写入密码后新增 `diag.pass` 埋点
  （bit0=request 带来的密码 bit1=写入后 LCSharedUtils 读到），补上 XPC 路径的可观测性。

验证：`diag.pass state=3` + `diag.hooks bit0=1` 即密码链路打通；若仍白屏，
下一步看 `diag.dyld` / `diag.mmap` 定位 JITLess 改道本身。

### 架构差异：guest 安装位置决定 JITLess 是否可行

这是 SLtool 与上游最本质的一处分歧，密码修好后会直接撞上：

| 项目 | 上游 LiveContainer | SLtool 现状 |
|---|---|---|
| guest 安装根 | App Group 内 `LiveContainer/Applications`（`NSExtensionGuestHooksInit(appURL, …)` 传入） | 宿主私有容器 `NSHomeDirectory()/Documents/Applications`（`SLContainerRuntime.m:704`） |
| appex 对该目录权限 | 读写（同 App Group，`rename` 同文件系统内可完成） | 只有 security-scoped bookmark 的读权限，跨容器 |
| JITLess `rename` 改道 | 成功 | **跨 Application 容器，`rename` 返回 EXDEV / EACCES** |

`jitless_hook_mmap`（Dyld.m:640-690）绕过沙盒的手段是：

```c
sprintf(newTmpPath, "%s/Documents/.fd%d.dylib", LP_HOME_PATH, fd);
rename(filePath, newTmpPath);        // ← 源在宿主私有容器，目标在 appex 容器
map = __mmap(addr, len, prot, flags, fd, offset);
rename(newTmpPath, filePath);
```

`rename(2)` 不跨文件系统；两个 Application 容器之间通常返回 `EXDEV`，
权限不足时返回 `EACCES`。0.6.169 起 `diag.mmap` 的 bit8-15 / bit16-23
分别编码 rename / 二次 mmap 的 errno，可直接定性。

若确实返回 EXDEV / EACCES，那么"密码链路修好"仍不足以让 guest 起来，
必须二选一：

1. **把 guest 迁到 App Group**（对齐上游）：`SLContainerRuntime` 的
   `applications` 根改为 `group.com.hoko20.SLtool/LiveContainer/Applications`。
   改动面大（导入、签名、Data 容器、偏好迁移都要跟着走），但这是唯一能让
   NSExtension + JITLess 真正对齐上游的路径。
2. **回到无沙盒 XPC 路径**：0.6.159~163 已多次证明 guest 能 `dlopen` 成功，
   代价是偏离上游原生 NSExtension，且要另解后台终止链。

先拿 0.6.169 的 `diag.mmap` errno 数据，再决定走哪条。

### 刷新型安装的版本错位：`latest` 同名 asset + CDN 缓存

用户用 SLtool 自身「刷新应用」、填构建直链来装，不是手动下载 IPA。这条链路本身
没问题，问题出在发布侧：

`build.yml` 每次 `gh release delete latest` + `gh release create latest`，
asset 文件名固定为 `SLtool.ipa`。**URL 始终是同一个**
（`releases/download/latest/SLtool.ipa`），内容却被覆盖。GitHub 的下载 302
虽然带 `Cache-Control: no-cache`，但最终 asset 走 `objects.githubusercontent.com`，
同名覆盖后仍可能取到旧文件。

实测 `?t=<timestamp>` 破缓存**无效**：302 的 `Location` 会把 query 丢掉，重定向到
不带参数的同一路径。

结果就是：0.6.168 于 20:36 发布，用户 20:40 刷新，装到的仍是 0.6.167——
而 `diag.pass` 正是 0.6.168 才加的，于是日志里那一行"消失"，看起来像代码没生效。

对策（0.6.171 起）：

1. `build.yml` 在发布 `latest` 之外，额外 `gh release create "v$VERSION"`，
   asset URL 带版本号，是全新路径，不受同名覆盖影响。
2. `LiveProcessLauncher.isAvailable` 的 trace 增加 `version=%@ build=%@`，
   日志第一行就能确认跑的是哪一版，不用再靠"有没有某行诊断"反推。

验证方式：装完后看 `sl-multitask-trace.log` 首行 `isAvailable: appex=1 version=…`，
与 Release 页版本一致再继续判断。

## 10. 0.6.184：多任务窗口「开几秒白屏」的宿主侧三个成因

用户复现：点「在新窗口打开」→ 窗口出现 → 几秒后内容变白、快捷栏图标仍在。

这次不再靠猜，逐条对照上游 `LiveContainerSwiftUI/MultitaskSupport`（当前 main 与
`tools/upstream_reference/` 逐字节一致）后，定位到三处**SLtool 独有**的写法，
它们各自都能单独造成这个现象：

### 10.1 内存警告时宿主自己 SIGKILL 全部多窗口（根因）

`AppModel.observeMemoryPressure()` 收到 `didReceiveMemoryWarningNotification`
就 `MultiTaskRegistry.terminateAll()`。

为什么必现：拉起一个 guest 要几百 MB 的映射与初始化，宿主几乎必然在窗口出现的
几秒内收到一次内存警告。于是刚起来的 guest 被**宿主自己**杀掉。
FBScene 不会因为"客户端进程没了"主动发 settings diff，
`_performActionsForUIScene` 不会触发，`appTerminationCleanUp` 也就不执行 ——
窗口留在屏幕上，只剩 UIStackView 的 `systemBackground` 白底，快捷栏图标还在。

上游事实：`rg 'didReceiveMemoryWarning|terminateAll' /tmp/upsrc` 零命中，
LiveContainer 全仓库没有"内存压力杀窗口"的逻辑。

修复：只记日志，不结束进程（`AppModel.swift`）。账号切换时的 `terminateAll`
保留，那是用户主动动作。

### 10.2 初始 settings 缺 `deactivationReasons = 0`

上游 129-143 的初始 block 确实不写它，因为上游有 PiPManager：
`setBackgroundNotificationEnabled:` 的 hosting 分支会写
`foreground=YES; deactivationReasons=0`。SLtool 没有 PiP 这条路径，
系统给子场景的初始"后台原因位"就没人清 —— 场景一创建就是 deactivated，
guest 画完启动页就停住。

修复：初始 block 补 `settings.deactivationReasons = 0`（值与上游
`setBackgroundNotificationEnabled:` 完全一致，不是新语义）；并且
`_performActionsForUIScene` 收到系统主动给出的 deactivation diff 时，
用同一句写回拉一次。**只在宿主自己前台（applicationState==Active 且
宿主 scene 是 foregroundActive）时才拉**，用户切走 App 时不拉，
避免把普通窗口做成 PiP 保活。不挂任何定时器、不轮询。

### 10.3 进程死了窗口不知道（白底一直挂着）

上游 `AppSceneViewController.m:99-101` 的 `setRequestInterruptionBlock:`
第一句就是 `[weakSelf appTerminationCleanUp]`。SLtool 把扩展对象搬到了
`LiveProcessLauncher`，中断回调只 dump 了 journal，**没有清理场景** ——
于是 guest 无论因为什么原因退出，窗口都停在白底。

修复：
- `LiveProcessLauncher` 的中断回调里调用窗口的 `appTerminationCleanUp`；
- 窗口侧加一个**只做收尾**的 1.5s 判活（连续 2 次判死才动手），
  与 0.6.160 删掉的「0.8/2/4s 定时强拉前台」不是一回事：
  它不写 foreground、不保活，只负责在进程确实没了时关窗口；
- `isAppRunning` 从上游的 `getpgid(pid)>0` 单判据改成
  `kill(pid,0)==0 || errno==EPERM || getpgid>0`。自签包被重写 entitlements 后
  `getpgid` 可能返回 `-1 EPERM`，上游那一行会把活着的 guest 判成死，
  第一次 diff 就 `destroyScene` —— 同样表现为"窗口还在、内容变白"。

### 10.4 顺手补齐的两处上游行为

| 项 | 上游 | 0.6.183 | 0.6.184 |
|---|---|---|---|
| `viewDidMoveToWindow:shouldAppearOrDisappear:` 注销 diff action | 有 | 无 | 有（用注册时的 hostScene 注销，`self.view.window` 在那时已是 nil） |
| 结束 guest 的方式 | `[extension _kill:SIGTERM]` | `kill(pid, SIGTERM)`（沙盒常 EPERM，点关闭无反应） | 优先 `_kill:`，失败退回 `kill()` |

### 10.5 下次真机怎么确认是哪一条

`sl-multitask-trace.log` / Console 里看三类行：

| 日志 | 含义 |
|---|---|
| `收到内存警告（N 个多窗口仍在运行，未主动结束…）` | 10.1 的触发时机确实在启动后几秒内出现过 |
| `[SLtool][scene] 系统 set deactivated（foreground=0 reasons=…），按上游写法拉回` | 10.2 成立：系统确实把子场景置后台了 |
| `[SLtool][window] guest 已退出（连续 2 次判死），关闭窗口而不是留白底` | guest 真的死了；窗口不再留白，接着查 `sl-crash.log` / `sl-guest.log` 的死因 |

三条都没出现、但画面仍然白：问题不在场景层，按第 9 节的 `diag.*` 通道继续查
JITLess 改道（`diag.mmap` 的 errno 位）。
