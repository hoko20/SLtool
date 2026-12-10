# SLtool 自签 / 续签：App ID、App Group 与宿主—容器关系

> 本文覆盖两条签名路径：
> 1. **用户实际使用的路径：SLtool 自身「自签 / 续签」**（设置 → 容器签名证书 → 重签并重装自身）；
> 2. 外部 iloader / isideload 路径（下文历史分析）。
>
> 两者都保证宿主 App 与 `LiveProcess.appex` 共享同一个 App Group，但 group 命名规则不同。
>
> 结论先行：**签名流程本身与代码逻辑改动无关**；宿主与容器共享同一个 App Group，
> 这是宿主与容器能够通信的前提。
>
> 注意：App Group 对齐只解决**权限层**问题，不能推出"运行时 scene 状态稳定"。
> 真机验证表明前台保活 / 判活重试仍然必需，不能仅凭权限对齐就移除。

---

## 0. 实际链路：SLtool 自身自签 / 续签

用户确认本机不使用 iloader，而是用 **SLtool 软件自身的自签 / 续签**。对应代码：

- 入口：`CertificateView.swift` → `resignSelf()` → `AppModel` → `InstallPipeline.installSelf(...)`
- `installSelf` 若配置了「自身更新地址」会下载最新 IPA；否则打包当前 `Bundle.main.bundleURL`
- 统一进入 `perform(..., isSelfSign: true)`，`ProvisioningService.ensureAppGroup(...)` 在申请 profile 前关联 App Group

### 0.1 签名后的 App ID

| 组件 | 实际 App ID | 来源 |
|---|---|---|
| 宿主 SLtool.app | `com.hoko20.SLtool.<TEAMID>` | `selfTargetBundleID`，`selfSignUsesTeamID` 默认开启；`selfBundleIDTeam` 可覆盖 team 段 |
| LiveProcess.appex | `com.hoko20.SLtool.<TEAMID>.LiveProcess` | `alignEmbeddedExtensionIdentifiers` 改写为 `<宿主ID>.<扩展目录名>` |

若关闭 `selfSignUsesTeamID`，宿主为 `com.hoko20.SLtool`，appex 为 `com.hoko20.SLtool.LiveProcess`。

### 0.2 App Group

`ProvisioningService.swift:40`：

```swift
let groupID = "group.\(team.identifier).com.hoko20.SLtool"
```

即 `group.<TEAMID>.com.hoko20.SLtool`。这与 iloader 的 `group.com.hoko20.SLtool.<TEAMID>` **顺序不同**，但同样满足免费账号 group 必须以 `group.<TeamID>.` 开头的要求。

分配与继承：

- `ensureAppGroup` 创建/复用该 group 并 `assignAppGroups` 给宿主 App ID
- 自签时只给宿主申请一份 profile（`for target in [bundle]`）
- `AppBundleSigner.profile(for:)` 对 appex 找不到独立 profile 时回退到 `profiles.first`，即宿主 profile
- SideSign `CodeSignerAPI.prepare` 以 profile entitlements 为准生成签名 XML；appex 复用宿主 profile，因此 host 与 appex 的 `com.apple.security.application-groups` 完全一致

### 0.3 运行时识别

`LCSharedUtils.appGroupID` 的 `possibleAppGroups` 没有硬编码 `group.<TEAMID>.com.hoko20.SLtool`，但后续 `SecTaskCopyValueForEntitlement` 会直接从自身签名读取 `com.apple.security.application-groups` 的第一个值，因此自签链路可以正确识别。

当前多任务已能启动且日志出现 `configok`，证明 App Group 在运行链路中是通的。

### 0.4 测试 0.6.158 的正确操作

直接使用 SLtool 自身的「重签并重装自身 / 自身续签」即可：

- 配了「自身更新地址」：会自动下载 `latest` 的 0.6.158 并用当前账号证书重签安装
- 没配更新地址：先安装 0.6.158 IPA，再用「重签并重装自身」打包当前 bundle 重签

不需要也不应该切换到 iloader；切换签名工具只会把 App Group 命名改成另一套，增加无关变量。

---

## 1. 签名前的字面量 ID

项目 `project.yml` 中的原始配置：

| 位置 | 组件 | bundle id |
|---|---|---|
| `project.yml:58` | 宿主 SLtool.app | `com.hoko20.SLtool` |
| `project.yml:129` | 容器 LiveProcess.appex | `com.hoko20.SLtool.LiveProcess` |

此阶段两份 bundle id 是纯字面量，不含 team 后缀。

---

## 2. 签名时 iloader 做了什么

`isideload/src/sideload/sideloader.rs:110-113`：

```rust
let main_bundle_id = app.main_bundle_id()?;                       // com.hoko20.SLtool
let main_app_name = app.main_app_name()?;
let main_app_id_str = format!("{}.{}", main_bundle_id, team.team_id);
app.update_bundle_id(&main_bundle_id, &main_app_id_str)?;
```

`team.team_id` 即 Apple 开发者账号的 Team ID。宿主的 bundle id 被就地改写。

### 2.1 appex 的 bundle id：替换前缀、保留后缀

`isideload/src/sideload/application.rs:160-186`：

```rust
pub fn update_bundle_id(
    &mut self,
    main_app_bundle_id: &str,
    main_app_id_str: &str,
) -> Result<(), Report> {
    let extensions = self.bundle.app_extensions_mut();
    for ext in extensions.iter_mut() {
        if let Some(id) = ext.bundle_identifier() {
            if !(id.starts_with(main_app_bundle_id) && id.len() > main_app_bundle_id.len()) {
                bail!(SideloadError::InvalidBundle(...));
            } else {
                ext.set_bundle_identifier(&format!(
                    "{}{}",
                    main_app_id_str,
                    &id[main_app_bundle_id.len()..]
                ));
            }
        }
    }
    self.bundle.set_bundle_identifier(main_app_id_str);
    Ok(())
}
```

推导过程：

```
com.hoko20.SLtool.LiveProcess
  └─ 去掉前缀 com.hoko20.SLtool      →  .LiveProcess
  └─ 拼到新主 ID 后面                  →  com.hoko20.SLtool.<TEAMID>.LiveProcess
```

### 2.2 签名后的实际 App ID

| 组件 | 签名后 App ID |
|---|---|
| 宿主 SLtool.app | `com.hoko20.SLtool.<TEAMID>` |
| 容器 LiveProcess.appex | `com.hoko20.SLtool.<TEAMID>.LiveProcess` |

 appex 的 id 不是在末尾追加 team 后缀，而是把主 bundle id 整段替换掉，`.LiveProcess` 后缀保留。

---

## 3. App Group 的生成与分配

### 3.1 生成规则

`isideload/src/sideload/sideloader.rs:136-148`：

```rust
let group_identifier = format!(
    "group.{}",
    if Some(SpecialApp::SideStoreLc) == special {
        format!("com.SideStore.SideStore.{}", team.team_id)
    } else {
        main_app_id_str.clone()
    }
);

let app_group = self
    .dev_session
    .ensure_app_group(&team, &main_app_name, &group_identifier, None)
    .await?;
```

SLtool 不属于 `SideStoreLc` 特殊应用，走 else 分支：

```
group_identifier = "group." + main_app_id_str
                 = group.com.hoko20.SLtool.<TEAMID>
```

**只有一个 TEAMID 后缀。** 双 TEAMID 只在特定续签场景下出现（见第 5 节）。

`ensure_app_group` 的实现（`isideload/src/dev/app_groups.rs`）是"先查后建"：

- `list_app_groups` 查开发者后台已存在的 group
- 命中 `identifier` 完全一致的直接复用
- 否则 `add_app_group` 自动注册一个新 group

### 3.2 分配给所有 app id（含 appex）

`isideload/src/sideload/sideloader.rs:150-157`：

```rust
for app_id in app_ids.iter_mut() {
    app_id.ensure_group_feature(&mut self.dev_session, &team).await?;
    self.dev_session
        .assign_app_group(&team, &app_group, app_id, None)
        .await?;
}
```

`app_ids` 包含主 App 与所有 appex。循环体对**每一个** app id 都分配同一个 `app_group`。

### 3.3 appex 复用主 profile

`isideload/src/sideload/sideloader.rs:189-204`：

```rust
ExtensionsBehavior::ReuseMain => {
    let main_entitlements =
        ProvisioningProfile::parse(main_provisioning_profile.encoded_profile.as_ref())?
            .entitlements()
            .clone();
    for ext in app.bundle.app_extensions() {
        provisioning_profiles.push((
            ext.bundle_identifier().unwrap_or_default().to_string(),
            main_provisioning_profile.clone(),
            main_entitlements.clone(),
        ));
    }
}
```

因此 appex 签名中 `com.apple.security.application-groups` 的值与宿主完全一致。
这是"宿主写、容器读"能够成立的根本原因。

---

## 4. 链路图

宿主与容器共享同一个 App Group 容器，签名与运行时的完整链路如下：

```mermaid
flowchart TB
    subgraph SIGN["签名阶段 · isideload sign_app"]
        direction TB
        A["项目原始配置<br/>com.hoko20.SLtool<br/>com.hoko20.SLtool.LiveProcess"]
        B["update_bundle_id<br/>替换前缀并保留后缀"]
        C["宿主 App ID<br/>com.hoko20.SLtool.&lt;TEAMID&gt;"]
        D["容器 App ID<br/>com.hoko20.SLtool.&lt;TEAMID&gt;.LiveProcess"]
        A --> B
        B --> C
        B --> D
    end

    subgraph GROUP["App Group 分配"]
        E["ensure_app_group<br/>group.com.hoko20.SLtool.&lt;TEAMID&gt;"]
        F["assign_app_group<br/>遍历所有 app id"]
        G["ReuseMain<br/>appex 复用主 profile"]
        E --> F
        F --> G
    end

    C --> E
    D --> E

    subgraph RUNTIME["运行阶段 · 共享容器"]
        direction LR
        H["宿主 SLtool<br/>写启动参数 / 证书密码 / guest journal"]
        I[("App Group 共享容器<br/>NSUserDefaults suiteName<br/>appGroupPath")]
        J["容器 LiveProcess.appex<br/>读配置并启动 guest"]
        H -->|写入| I
        I -->|读取| J
    end

    G --> I
    C -.->|beginExtensionRequest| J
    J -.->|identifier 回调| C
```

对照的静态关系图（与上文 Mermaid 表达同一结构）：

<details>
<summary>展开 SVG 源码</summary>

```svg
<svg role="img" viewBox="0 0 680 268" width="100%" xmlns="http://www.w3.org/2000/svg">
<title>SLtool 宿主与 LiveProcess 容器的 App ID 和 App Group 关系</title>
<desc>签名后宿主与 appex 各自获得带 team 后缀的 App ID，两者共享同一个 App Group 容器。</desc>
<defs>
<marker id="arrow" viewBox="0 0 10 10" refX="8" refY="5" markerWidth="6" markerHeight="6" orient="auto-start-reverse">
<path d="M2 1L8 5L2 9" fill="none" stroke="context-stroke" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round"/>
</marker>
</defs>
<rect x="40" y="20" width="600" height="225" rx="20" fill="#E6F1FB" stroke="#185FA5" stroke-width="0.5"/>
<text x="60" y="43" font-family="var(--font-sans)" font-size="12" font-weight="400" fill="#0C447C" dominant-baseline="central">签名后的 SLtool.app</text>

<rect x="60" y="62" width="270" height="86" rx="12" fill="#E1F5EE" stroke="#0F6E56" stroke-width="0.5"/>
<text x="76" y="86" font-family="var(--font-sans)" font-size="14" font-weight="500" fill="#04342C" dominant-baseline="central">宿主 · SLtool</text>
<text x="76" y="111" font-family="var(--font-mono)" font-size="12" fill="#0F6E56" dominant-baseline="central">com.hoko20.SLtool.&lt;TEAMID&gt;</text>
<text x="76" y="132" font-family="var(--font-sans)" font-size="12" fill="#0F6E56" dominant-baseline="central">主 App ID</text>

<rect x="350" y="62" width="270" height="86" rx="12" fill="#EEEDFE" stroke="#534AB7" stroke-width="0.5"/>
<text x="366" y="86" font-family="var(--font-sans)" font-size="14" font-weight="500" fill="#26215C" dominant-baseline="central">容器 · LiveProcess.appex</text>
<text x="366" y="111" font-family="var(--font-mono)" font-size="11" fill="#534AB7" dominant-baseline="central">com.hoko20.SLtool.&lt;TEAMID&gt;.LiveProcess</text>
<text x="366" y="132" font-family="var(--font-sans)" font-size="12" fill="#534AB7" dominant-baseline="central">扩展 App ID</text>

<path d="M195 148 L230 173" fill="none" stroke="#888780" stroke-width="1.5" marker-end="url(#arrow)"/>
<path d="M485 148 L450 173" fill="none" stroke="#888780" stroke-width="1.5" marker-end="url(#arrow)"/>

<rect x="140" y="175" width="400" height="50" rx="10" fill="#FAEEDA" stroke="#854F0B" stroke-width="0.5"/>
<text x="340" y="192" font-family="var(--font-sans)" font-size="13" font-weight="500" fill="#412402" text-anchor="middle" dominant-baseline="central">共享 App Group 容器</text>
<text x="340" y="211" font-family="var(--font-mono)" font-size="12" fill="#854F0B" text-anchor="middle" dominant-baseline="central">group.com.hoko20.SLtool.&lt;TEAMID&gt;</text>
</svg>
```

</details>

---

## 5. 自签与续签的实际结果

### 5.1 续签机制

iloader 主仓 `src-tauri/src/sideload.rs` 中只有 `sideload` 与 `install_sidestore_operation` 两个安装入口，
**没有独立的 refresh 函数**。续签就是重新走一遍 `sideload` → `Sideloader::sign_app`，
第 2、3 节的权限注入每一步都完整重放。

签名用的 entitlements 来自 provisioning profile（`sign.rs` 中 `profile.entitlements().clone()`），
IPA 自带的 entitlements 文件在签名时会被忽略。所以续签后的权限结构与首次签名完全一致。

### 5.2 单 TEAMID 与双 TEAMID

| 场景 | 输入 IPA 的 bundle id | 签名后 App ID | 签名后 group |
|---|---|---|---|
| 从 GitHub 下载的 unsigned IPA 重新签 | `com.hoko20.SLtool` | `com.hoko20.SLtool.<TEAMID>` | `group.com.hoko20.SLtool.<TEAMID>` |
| 从设备 dump 出已签 app 再签一次 | `com.hoko20.SLtool.<TEAMID>` | `com.hoko20.SLtool.<TEAMID>.<TEAMID>` | `group.com.hoko20.SLtool.<TEAMID>.<TEAMID>` |

第二种情况下 `update_bundle_id` 会把已有的 team 后缀再拼一次。这不是默认场景，
但代码已完整覆盖：`LCSharedUtils.m` 的 `appGroupID` 有三条命中路径——

1. 探测列表单 TEAMID 格式 `group.com.hoko20.SLtool.<TEAMID>`
2. `SecTaskCopyValueForEntitlement` 从自身签名直接读真实的 `com.apple.security.application-groups`
3. 从 `bundleIdentifier` 去掉 `.LiveProcess` 反推 `group.<hostID>`，天然支持双 TEAMID

### 5.3 与其他签名工具对比

| 签名方式 | App Group 来源 | 多任务状态 |
|---|---|---|
| iloader 首次装 / 续签 | 自动注册并分配给所有 app id | 宿主与容器共享 group，一次即成 |
| SideStore | 注入 `group.com.SideStore.SideStore.<TEAMID>` | 共享 group，一次即成 |
| AltStore | 注入 `group.com.rileytestut.AltStore.<TEAMID>` | 共享 group，一次即成 |
| 会改写 entitlements 的其他工具 | 不保证有稳定共享 group | 签名成功，但容器读不到宿主配置 |

---

## 6. 容器与宿主的关系

### 6.1 结构关系

`LiveProcess.appex` 不是独立 App，是宿主 App 的 PlugIn：

- 被嵌在 `SLtool.app/PlugIns/LiveProcess.appex`，随宿主一起签名、一起安装
- 不能脱离宿主单独存在
- 由系统在选择 extension 时拉起独立进程

### 6.2 启动链路

1. 宿主调用 `beginExtensionRequestWithInputItems:completion:` 发起请求
2. 系统在独立进程启动 appex
3. appex 从共享容器读取宿主写入的启动参数、证书密码、guest journal
4. appex 启动 guest，identifier 回调宿主
5. 宿主把 guest 场景挂到自己的多任务窗口上

### 6.3 为什么共享 group 是硬前提

group 不同 → appex 读不到宿主写入的配置 → NSExtension 拿不到 identifier →
表现为 `Process is no longer running`。

App Group 对齐只是让容器**能读到**宿主写入的配置，解决的是权限问题。
scene 的 `foreground` 状态会被系统 scene diff 覆写、权限弹窗会临时抢走 keyWindow、
进程组切换的瞬态会让判活误判——这些是**运行时行为**，与权限是否对齐无关。

因此前台保活 watchdog、定时强拉、连续判死 streak、NSExtension 启动重试这几处补偿
在侧载环境下仍然必需。0.6.151 曾尝试移除它们，真机测试确认白屏与图标消失问题复现，
已在后续版本回滚。

---

## 7. 源码索引

| 结论 | 源码位置 |
|---|---|
| 宿主 / appex 原始 bundle id | `project.yml:58` / `:129` |
| 主 bundle id 加 team 后缀 | `isideload/src/sideload/sideloader.rs:110-113` |
| appex 前缀替换、后缀保留 | `isideload/src/sideload/application.rs:160-186` |
| App Group 生成规则 | `isideload/src/sideload/sideloader.rs:136-148` |
| group 分配给所有 app id | `isideload/src/sideload/sideloader.rs:150-157` |
| appex 复用主 profile | `isideload/src/sideload/sideloader.rs:189-204` |
| group 先查后建 | `isideload/src/dev/app_groups.rs` |
| entitlements 取自 profile | `isideload/src/sideload/sign.rs` |
| iloader 安装入口 | `iloader/src-tauri/src/sideload.rs` |
| group 探测与兜底 | `Dependencies/LiveContainerRuntime/Core/LCSharedUtils.m` |

---

## 8. 容器 App / 插件签名方案（SecCodeSigner，2026-12）

### 8.1 当前方案

容器 App 主程序与插件 dylib / framework 内二进制**统一使用 Security.framework 的 `SecCodeSigner`**，
与 LiveContainer nightly 的 `LCUtils signAppBundleWithURL` / `signFilesWithURLs` 同链路：

- 代码：`SLtool/Core/Container/ContainerSigner.swift`
  - guest：`ensureSigned` → `signBundle` → `SecuritySigner.sign(withAppURL:)`
  - 插件：`ModuleSigner` → `SecuritySigner.sign(withFileURLs:)`
- 签名器实现：`Dependencies/LiveContainerRuntime/Codesign/CodeSigner.m`（与 LC nightly 一致）
- 流程：枚举包内所有 Mach-O → 逐个「复制到 `.lc-sign-*` → 签名 → rename 换 inode」；
  identifier 固定写宿主 bundle id，不带描述文件 / entitlements
- 校验：写完后用 `SLCodeSignature.problem(ofExecutable:expectedID:teamID:)` 逐页校验；
  文件不合法时用导入时备份的原始主程序重建（`pristineExecutable`）后重签
- 插件额外用内核 `F_CHECK_LV`（`SLCodeSignature.kernelTrustsExecutable`）确认 dlopen 会被接受

v6 起签名前会先剥掉旧签名：先调用系统 `kSecCSRemoveSignature`，失败时直接改 Mach-O 头摘掉
`LC_CODE_SIGNATURE`，再重新签名。这样旧版 zsign / CodeSignKit 留下的坏 SuperBlob 不会让
SecCodeSigner 在读旧签名阶段就报 `-67048` / `-67049`。证书链不完整时仍会自动装 Apple G3
中间证书并重试。

签名方案一旦改动，必须同步修改 `ContainerSigner.markerFormat`（当前 `v6`），
否则旧的 `SLSignMarker` 会让幂等判断跳过重签。

### 8.2 已知信号

| 现象 | 含义 |
|---|---|
| 日志 `容器 SecCodeSigner 重签 ...` | 本次走了 SecCodeSigner |
| 日志 `容器签名完成 id=... team=... datasizeOK=true inFile=true` | 结构校验通过 |
| 启动报 `code signature invalid (errno=1)` | 内核不接受该签名，需要回退签名器 |
| 插件 dlopen 报 `file system sandbox blocked mmap()` | 两处都要对：LiveProcess.appex 的 entitlements 要带 `get-task-allow`（上游同样如此）；插件加载必须走 `jitless_hook_dlopen`（`TweakLoader.m` 的 `loadTweakAtURL` 已改），否则 mmap 断点窗口不会覆盖插件。`jitless_hook_mmap` 只用一条已验证的路径：解析符号链接 → rename 到 `LP_HOME_PATH/Documents/.slmmap` → 用同一个 fd 映射 → rename 回去。`diag.mmap` 的 `state=11` 表示 rename 与映射都成功（bit0 到达、bit1 rename、bit3 映射），`state=1` 表示失败，具体原因看 guest 日志里的 `mmap fail: rename errno=...` 或 `mmap fail: rename ok, mmap errno=...` |

### 8.3 如果 SecCodeSigner 出问题：恢复 zsign（备用方案）

zsign 代码已从主分支移除，但完整保留在 git 历史里，按下面步骤恢复即可：

1. 取回 zsign 依赖与包装层（提交 `d8e5f08` 是 guest 用 zsign 的版本，`f3ce041` 是插件 zsign 兜底版本）：

   ```bash
   git checkout d8e5f08 -- Dependencies/ZSign
   git checkout d8e5f08 -- SLtool/Core/ContainerRuntime/SLLiveContainerSigner.h
   git checkout d8e5f08 -- SLtool/Core/ContainerRuntime/SLLiveContainerSigner.m
   ```

2. 在 `project.yml` 恢复包与依赖：

   ```yaml
   packages:
     ZSign:
       path: Dependencies/ZSign
   # 宿主 target 的 dependencies 里恢复：
   - package: ZSign
     product: ZSign
   ```

3. 在 `SLtool/Core/ContainerRuntime/SLtool-Bridging-Header.h` 恢复：

   ```objc
   #import "SLLiveContainerSigner.h"
   ```

4. 在 `ContainerSigner.swift` 恢复调用（可从 git 历史直接取整段）：

   ```bash
   git show d8e5f08:SLtool/Core/Container/ContainerSigner.swift
   ```

   关键是 `ZSignBridge.sign(bundleURL:bundleID:p12:password:)` 和 `ZSignBridge` 包装，
   guest 签名时还需要：
   - 把宿主 `embedded.mobileprovision` 覆盖进 guest bundle（zsign 从它读 entitlements）
   - `bundleID` 传宿主 bundle id
   - 签完调用 `replaceWithFreshInode` 换 inode（zsign 会原地改写签名区）

5. 把 `markerFormat` 再升一版（当前是 `v6`，再回退时改成 `v7`），强制所有容器 App 重新签一次。

### 8.4 选择建议

- 新版 iOS / 正常证书：优先 SecCodeSigner（当前方案），与上游一致、依赖更少。
- 如果 SecCodeSigner 在某个系统版本上生成的结构被内核拒绝，且用户态校验通过但启动仍失败，
  再按 8.3 临时回退 zsign；定位清楚后再决定是否恢复双链路。

