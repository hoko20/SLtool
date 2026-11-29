# 第三方与许可证

## 本项目

SLtool 以 **AGPL-3.0** 发布，完整协议见仓库根目录的 `LICENSE`。

## 运行时来源

容器功能（在 SLtool 进程内运行第三方应用）将并入 LiveContainer 的运行时代码：

- 项目：LiveContainer（https://github.com/LiveContainer/LiveContainer）
- 许可证：AGPL-3.0
- 计划并入的部分：`LiveContainer/` 核心（`LCBootstrap`、`dyld_bypass_validation`、`LCMachOUtils`、`LCSharedUtils`）、`litehook`、`fishhook`、`LiveProcess`
- 界面不复用，由 SLtool 自己实现

一旦并入，SLtool 整体继续按 AGPL-3.0 分发，修改后的源码同样公开在本仓库。

## 其它依赖

| 依赖 | 用途 | 许可证 |
|---|---|---|
| SideSign | Apple ID 认证、证书、描述文件、签名 | 见 Dependencies/SideSign |
| Minimuxer | 设备通道、安装、DDI 挂载 | 见 Dependencies/minimuxer |
| ZIPFoundation | IPA 解包与打包 | MIT |
| AnisetteKit | Anisette 请求头 | 见上游 |

## 当前状态

- `0.6.6`：容器页完成导入 / 归档 / 列表；LiveContainer 核心源码已编入 host target，App Group 检测与 guest 包校验可用
- 进程入口接管（`LCBootstrap` 加载 guest 主程序）尚未接入：`launchGuestAtPath` 会返回明确错误码，容器内应用当前不可启动，界面已标注「暂不可运行」
- 下一阶段：接通进程入口接管后开放容器内应用启动