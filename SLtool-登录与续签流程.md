# SLtool 登录与续签流程

> 适用版本：0.6.296 起
> 涉及代码：`Core/Auth/AnisetteService.swift`、`Core/Auth/AuthService.swift`、`App/AppModel.swift`、`Features/Account/SignInView.swift`
> 文档目的：说明 Apple ID 登录、2FA、Anisette 设备指纹、会话续期之间各自的角色与调用链，以及遇到 `-22421 / 1100` 时程序实际做了什么。

---

## 一、先分清三样东西

很多"登录失效"的困惑，来自把下面三样东西混为一谈。它们的生命周期完全不同：

| 名称 | 是什么 | 谁决定它过期 | 典型有效期 |
|---|---|---|---|
| **Anisette** | 一份设备指纹数据（`X-Apple-I-*` 请求头 + ADI blob + 时间戳），回答"我是哪台设备" | Apple 按时间戳判断 | 容忍小时级偏差；本 App 只复用 5 分钟 |
| **Session / Token** | Apple 颁发的授权令牌，回答"这个账号授权过了没" | Apple 颁发，可被提前作废 | 小时 ~ 天；失效表现为 `1100` |
| **2FA 验证码** | 一次性的二次验证凭据 | 用一次即失效 | 秒~分钟级 |

结论：**5 分钟不是"登录状态的有效期"**，它只是 Anisette 这份设备数据在本地的复用窗口。登录状态由 token 决定，跟这 5 分钟无关。

会话侧真正的时间参数是（`AppModel.swift`）：

- `renewLeadTime = 45 分钟`：令牌剩余不足 45 分钟就提前续期。
- `renewedAccount` 校验窗口：令牌离过期还早时 6 小时内不再校验；临近过期时 10 分钟。
- `operationSessionTTL = 120 秒`：一次批量操作内复用同一份会话，避免每个应用都换一次 Anisette。

---

## 二、Anisette 缓存：按用途分槽的 5 分钟复用

### 2.1 为什么要缓存

"设置 → 账号 → 校验"成功后紧接着"刷新安装"，如果每一步都向 Anisette 节点重新要一份设备数据，既慢又容易撞上网络抖动——用户看到的就是"校验有效，但刷新第一步卡住/报错"。Apple 只在时间戳偏差达到**小时级**后才拒绝，所以 5 分钟内复用一份是完全安全的。

### 2.2 为什么要按用途隔离

早期实现是全局单例缓存，且复用的身份键里不含账号和用途——登录时取的那份会被随后的校验、续期、批量刷新直接复用。如果这份恰好参与过一次被 Apple 拒绝的认证，错误就会沿整条链路放大。

现在 `AnisetteService.Scope` 把用途分成四类，各自独立缓存：

```swift
enum Scope: String {
    case login       // 交互式登录
    case verify      // 手动点「校验」
    case renew       // 令牌过期续期
    case operation   // 日常业务请求前 freshen
}
```

缓存是**按 scope 分槽**的字典 `freshByScope: [Scope: FreshAnisette]`，不是单个变量。这一点很关键：如果只用一个槽，登录和校验交替调用会互相踢掉彼此的缓存，scope 隔离形同虚设，反而增加节点请求。

身份键（决定缓存是否命中）：

```
scope | deviceUUID | 手动节点 | 固定节点 | anisetteOverrides
```

换节点、换指纹、清缓存会让对应缓存立即失效。

### 2.3 什么时候强制换新（`forceFresh`）

`fetch(settings:scope:forceFresh:)` 默认复用缓存；`forceFresh: true` 只清**当前 scope** 的缓存，不影响其他用途。

| 调用场景 | scope | forceFresh | 理由 |
|---|---|---|---|
| 交互式登录 `signIn` | `.login` | ✅ | 登录低频，用一份全新的设备身份最稳 |
| 手动校验 `verify` | `.verify` | ❌ | 短时复用安全，避开节点抖动 |
| 续期 `renew` | `.renew` | ❌ | 后台续期不能强依赖"必须连上节点" |
| 业务前 `freshen` | `.operation` | ❌ | 批量刷新由 120 秒会话缓存再兜一层 |

> 教训：曾经把 `verify/renew/freshen` 都改成 `forceFresh`，结果静默续期变成"必须连上 Anisette 节点"，节点一抖就续期失败、反而要求用户重新登录。这是错误的方向，已回退。

---

## 三、交互式登录流程

入口：`AppModel.signIn` → `AuthService.signIn` → `SignInView` 提供验证码回调。

```
用户输入 Apple ID / 密码
        │
        ▼
AnisetteService.fetch(.login, forceFresh: true)   ← 取一份全新设备指纹
        │
        ▼
portal.authenticate(appleID, password, anisetteData, verificationHandler)
        │
        ├─ 需要 2FA → verification handler
        │       ├─ .selectDeliveryMethod：默认自动选「受信任设备」（整轮只做一次）
        │       └─ 其他请求：等待用户输入验证码，返回 .verificationCode
        │
        ├─ 成功 → 拿 account + session
        │          → 取团队 → 恢复保险库证书（同账号重登时 serial 不变，避免身份漂移）
        │
        └─ 失败 → 见「五、错误处理」
```

### 3.1 2FA 回调的健壮性

`SignInViewModel.verification` 用 `CheckedContinuation` 把回调式 API 桥成 async：

- SideSign 可能就同一个 2FA 请求回调多次（重试/重发）。新的 continuation 到来时，先把旧的以"验证请求已更新，请重新提交"结束，避免登录永久挂起。
- 登录结束（成功/失败/取消）时 `cancelPendingVerification()` 收尾，防止 continuation 泄漏。
- 这个内部错误文案在 UI 层被吞掉，换成"验证码请求已刷新，请重新输入一次验证码；账号密码不用改"。

### 3.2 认证层的网络重试与 2FA 门闩

`AuthService.withNetworkRetry` 对登录/校验/续期的认证请求做最多 3 次网络抖动重试（连接中断、超时、DNS 等），**账号密码错误或 2FA 不会重试**。

关键约束：一旦进入 2FA，就禁止任何认证层重试。原因是重试会重跑整个 `authenticate`、再次索要验证码，还会把 UI 的 continuation 搞乱。实现上用 `TwoFactorGate`：verification handler 被调用时 `mark()`，`canRetry: { !gate.isEntered }`。

---

## 四、会话续期流程（1100 自动重试）

令牌过期不会直接抛给用户，而是走统一续期链：

```
业务请求（安装/刷新/证书列表等）
        │
        ├─ 操作前 operationAccount()
        │    ├─ 会话新鲜（离过期 > 45 分钟）→ 只 freshen 一份 Anisette，不校验令牌
        │    └─ 已过期/临近过期 → renewedAccount() 续期
        │
        ├─ runWithRenewedSession 包裹业务请求
        │
        └─ 业务请求命中 1100（session has expired）
             ├─ renewedAccount(force: true) → silentReauthenticate
             │    └─ AuthService.renew：
             │         1. 有长效票据（idmsToken + sk + c）→ 直接换新 App Token（免密码/免验证码）
             │         2. 票据不可用 → 用本机 Keychain 保存的密码静默重登
             │         3. 都不行 → 抛"需要重新验证"的操作级错误
             └─ 用新会话自动重跑一次业务请求
```

`renew` 的顺序对齐 Gnoix / SideStore：长效票据优先，票据失败才降级密码重登。

### 4.1 一条不能碰的红线

**`runWithRenewedSession → renewedAccount(force:true) → silentReauthenticate` 这条链上不得插入任何"冷却/时间窗口/拒绝"分支。**

曾经加过 60 秒自动重登冷却，后果是：第一次 1100 重登成功后，第二次 1100 被冷却拦下，抛出中文文案（不含 `1100` 关键字），`runWithRenewedSession` 的 `isSessionExpired` 判断为 false，自动重试链直接断掉——用户看到"刷新失败"。

防密集重登靠的是已有的三道闸门，不需要再加：

1. `renewInFlight`：并发调用合并成一次。
2. `renewedAccount` 的校验窗口：短时间内不重复校验同一令牌。
3. `operationSessionTTL = 120 秒`：批量操作复用同一份会话。

---

## 五、错误处理：`-22421 / -22411`

### 5.1 根因

Apple 的 `-22421 / -22411` 是**对本次设备指纹 / 认证会话的临时拒绝**，不是密码错误。常见触发点：输完验证码后，2FA 之后那次递归认证沿用了同一份 Anisette。旧代码把英文原文 `"This action could not be completed. Try again. (-22421)"` 直接抛给用户，容易让人误以为密码错了。

### 5.2 现在的行为

`AuthService.serverErrorCode` 同时认错误枚举（`ServerError.underlyingError`）和文案尾部的 `(-22421)`，确保从原始错误里能解析出来。

命中 `-22421/-22411` 后：

1. **不再自动换 Anisette 重跑 `authenticate`。** 重跑必然再次触发 2FA，既重置用户刚输的验证码，又让 UI continuation 收到"验证请求已更新"。
2. 触发 `onAuthRetry` 回调，登录页显示说明；失败卡片提供「重试登录」按钮。
3. 点「重试登录」时，`SignInView` 调用 `AnisetteService.resetForLoginRetry()`：清掉全部节点的 ADI blob、清内存缓存、跳过上次失败节点，让 Apple 看到一份真正不同的设备身份；同时重置 `didAutoRequestTrustedDevice`，允许再次自动选受信任设备。
4. 文案明确告诉用户："账号密码没有错，不用改；验证码需要重新输入一次。"

> 注意：`forceFresh` 本身只清内存缓存，下一次 fetch 仍可能用同一节点的同一 ADI blob。要真正换设备身份，必须清 ADI——这就是 `resetForLoginRetry` 存在的理由。它只在用户手动点重试时调用，不会在后台续期里触发，因此不会莫名其妙要求重新 2FA。

### 5.3 其他错误码

| 错误 | 含义 / 处理 |
|---|---|
| `1100 / session has expired / 会话已过期` | 令牌对账号接口失效，走第四节续期链 |
| `503 / <html / unparseable` | Apple 认证服务暂时不可用，提示同步客户端信息或换节点 |
| `401` | 该 Anisette 节点被 Apple 拒绝，换节点 |
| `-45061 / not provisioned for this server` | 节点 ADI 失效，程序自动重置重试；仍失败则换节点/取消固定节点 |
| 网络中断类 | 程序内已自动重试，仍失败提示连 VPN / 换网络 |
| `tooManyAttempts` | 尝试次数过多，等一段时间再试 |
| `tooManyCertificates` | 证书数量已达上限 |

---

## 六、观测与排障

登录链路会打日志（设置 → 日志），每次登录单独计数，不跨次累加：

- `开始登录 <Apple ID>（Xcode <版本>）`
- `Anisette 命中 5 分钟内的复用缓存，跳过网络请求`
- `Anisette 网络抖动 <节点>，正在重试（n/2）`
- `登录成功：… · 认证请求 N 次 / 2FA 回调 M 次`
- `Apple 暂时拒绝本次认证（认证请求 N 次 / 2FA 回调 M 次），交由用户重试：…`

排查"一次登录打了几次请求 / 2FA 回调几次"时，直接看这两处计数即可判断是哪一层在放大。

常见现象与处理：

| 现象 | 判断 | 处理 |
|---|---|---|
| 校验有效但刷新卡住/报错 | Anisette 节点抖动 | 已由 5 分钟缓存 + scope 隔离缓解；仍失败换节点 |
| 老是提示登录失效，再点一次又好 | 旧令牌被反复送检 | 校验窗口 + 只 freshen 不校验 + 1100 自动重登已覆盖 |
| 输完验证码报 `-22421` | 2FA 后递归认证沿用了同一份指纹 | 点「重试登录」，按提示重新输一次验证码，账号密码不用改 |
| 提示"验证请求已更新" | 2FA 回调重复 | UI 已吞掉，按提示重新输入验证码 |
| 刷新提示"需要重新验证（1100）" | 连续两次 1100，后台无法代替输入验证码 | 到登录页重新登录一次并勾选「记住密码」，之后可自动续期 |

---

## 七、关键文件速查

| 文件 | 职责 |
|---|---|
| `Core/Auth/AnisetteService.swift` | Anisette 获取、ADI blob 按节点持久化、scope 缓存、节点分级与重试、错误分类 |
| `Core/Auth/AuthService.swift` | 登录/2FA/团队、校验、续期、freshen、网络重试、错误码解析与中文化 |
| `App/AppModel.swift` | 账号状态、会话节流、1100 自动重试链、证书恢复与保险库切换 |
| `Features/Account/SignInView.swift` | 登录 UI、2FA continuation 桥接、失败卡片与重试入口 |
| `Features/Settings/AnisetteServersView.swift` | 节点选择、客户端信息同步、ADI .clearAllBlobs 入口 |

### 相关文档

- `SLtool-签名与容器关系.md` — 证书、容器签名与身份一致性
- `SLtool-代码审计报告.md`
