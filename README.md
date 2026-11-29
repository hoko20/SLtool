# SLtool

从零编写的 iOS 自签安装工具（SwiftUI）。用于在设备上安装并刷新本地 IPA：登录 Apple ID、申请证书、签名、安装，全程中文界面。

> 全新工程，不包含 SideStore 的旧界面、storyboard、App Group 依赖、商店与新闻模块。

## 功能

- **账号**：Apple ID 登录、双重验证、开发团队选择
- **证书**：自动申请、复用、重新签发；p12 保存在本机
- **配对**：导入配对文件（文件选择或粘贴），本机回环通道连接设备
- **安装**：选择 IPA → App ID → 描述文件（含扩展）→ 重签 → 打包 → 安装
- **我的应用**：有效期倒计时、单应用刷新、全部刷新、打开、卸载
- **设置**：设备状态、证书、配对、Anisette 服务器、隧道模式、运行日志
- **中文界面**，无 App Group、无小组件、无新闻

## 结构

```
SLtool/
├── App/            入口、根视图、全局状态、路径
├── Core/
│   ├── Auth/       Apple ID 登录、Anisette
│   ├── Certificates/证书申请与 p12
│   ├── Pairing/    配对文件
│   ├── Device/     设备通道（minimuxer）
│   ├── Signing/    App ID / 描述文件 / 签名
│   ├── Install/    安装流水线
│   └── Models/     数据模型
├── Features/       我的应用、安装进度、账号、设置
├── Services/       存储、日志
├── UI/             设计系统、通用组件
└── Resources/      Info.plist、entitlements、图标
```

## 构建

依赖 XcodeGen 生成工程：

```bash
brew install xcodegen
xcodegen generate
open SLtool.xcodeproj
```

命令行出未签名 IPA：

```bash
xcodebuild -project SLtool.xcodeproj -scheme SLtool -sdk iphoneos \
  -configuration Release -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

推送到 `main` 后，GitHub Actions 会自动编译并上传 `SLtool-unsigned-<版本>.ipa`。

## 依赖

`Dependencies/` 内置两份源码，随仓库一起分发：

- [SideSign](https://github.com/SideStore/SideSign)：开发者门户 API、证书、签名
- [Minimuxer](https://github.com/SideStore/minimuxer)：设备通道、AFC、安装、DDI 挂载

## 说明

- 免费 Apple ID 签发的应用有效期 7 天，到期需刷新。
- 数据保存在 App 私有目录，卸载 App 会清除；卸载应用后需重新导入 IPA。
- iOS 17 及以上若安装时提示设备无响应，通常是设备端缺少可用的隧道接口，需要在设备上打开 LocalDevVPN 之类的隧道应用。
- 最低 iOS 26（界面使用 iOS 26 的 Liquid Glass API，工程部署目标为 iOS 26.0）。