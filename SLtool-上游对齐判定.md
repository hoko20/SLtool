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
   - 用 iloader 签名时由 isideload 保证（见 `SLtool-签名与容器关系.md`）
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
