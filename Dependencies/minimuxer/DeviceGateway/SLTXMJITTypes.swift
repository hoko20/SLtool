//
//  SLTXMJITTyps.swift
//  DeviceGatewayAPI
//
//  TXM JIT 会话对外暴露的公共类型。移植自 iLoaderX 的 JITProtocol /
//  JITSession.Event：SLtool 部署目标 iOS 26+，只保留 TXM 机型真正需要的
//  Universal / Legacy / Geode 三种内存准备协议与短 attach。
//

import Foundation

/// 调试器在 App 运行期应答内存准备请求的方式。
public enum SLJITProtocol: String, Sendable, CaseIterable {
    /// attach 后立即 detach。非 TXM 机型只需被调试即可拿到 JIT。
    case detach
    /// iOS 26 新 App 的通用协议：`brk #0xf00d`，x16 表示动作。
    case universal
    /// 老协议：`brk #0x69` 准备区域，准备若干次后 detach。
    case legacy
    /// maciOS：与 legacy 相同，但准备 3 个区域。
    case maciOS
    /// Geode 的补丁协议：`#0x69` 准备、`#0x70` 拷贝、`#0x71` detach。
    case geode

    /// 是否需要在 App 运行期保持 attach 并应答断点。
    public var staysAttached: Bool { self != .detach }

    /// legacy / maciOS 需要准备的区域数量。
    public var legacyRegionCount: Int {
        switch self {
        case .maciOS: return 3
        case .legacy: return 1
        default: return 0
        }
    }
}

/// 会话阶段，供 UI 显示进度。
public enum SLTXMJITPhase: String, Sendable {
    case connecting
    case launching
    case attaching
    /// JIT 已生效，调试器保持 attach 应答内存准备请求。
    case attached
    /// 会话正常结束。
    case ended
    /// 会话失败，附可读原因。
    case failed
}

/// 正在运行的 JIT 会话句柄，调用方可据此主动结束会话。
public protocol SLTXMJITSessionHandle: AnyObject, Sendable {
    func stop()
}

/// 会话事件，回调到主线程更新 UI。
public enum SLTXMJITEvent: Sendable {
    case phase(SLTXMJITPhase)
    /// 准备好一个区域（字节数）。
    case prepared(UInt64)
    /// 已附加到的进程 PID。
    case attachedTo(UInt64)
    /// 失败原因。
    case failure(String)
    /// 会话结束的总结，例如 "已准备 3 个区域"。
    case finished(String)
}
