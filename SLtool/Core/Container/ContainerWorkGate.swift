import Foundation

/// 串行化同一个容器包的「dylibify + 重签」。
///
/// 导入完成后的后台预热和用户点「启动」可能同时发生：两边都会改写 guest 主程序的
/// Mach-O 头并调用 zsign 重签。并发跑的结果是签名区一半来自旧文件、一半来自新文件，
/// 用户态逐页校验会报「第 0 页起共有 37860/46761 页不符」，随后再启动就是黑屏。
///
/// 用 actor 维护每个 bundle 路径的占用状态：后来者挂起等待，前一个完成并释放后
/// 才继续。释放必须显式调用（见 ContainerManager 的 do/catch），不能用
/// `defer { Task { await unlock } }` —— 那样新来的调用可能先拿到锁。
actor ContainerWorkGate {
    static let shared = ContainerWorkGate()

    private var busy: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func lock(_ key: String) async {
        if !busy.contains(key) {
            busy.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            waiters[key, default: []].append(continuation)
        }
        // 被唤醒即直接继承占用权（busy 始终为 true），避免第三个调用在这之间插队
    }

    func unlock(_ key: String) {
        if var list = waiters[key], !list.isEmpty {
            let next = list.removeFirst()
            waiters[key] = list.isEmpty ? nil : list
            // busy 保持 true，所有权直接转交给下一个等待者
            next.resume()
        } else {
            busy.remove(key)
        }
    }
}
