//
//  SLTXMJITCORE.swift
//  IdeviceGateway
//
//  TXM JIT 内存准备协议栈，移植自 iLoaderX（ios-app/JIT.swift 的 JITSession /
//  GDBRemote / GDBStopReply 与 DeviceConnection.swift 的 DebugServerSession）。
//
//  与 iLoaderX 的三点适配：
//   1) 复用 IdeviceGateway 已建立的 RSD adapter/handshake，不另开 DeviceConnection；
//      会话期间不要调用 invalidateConnection，否则底层指针会失效。
//   2) tunnel 保活由 minimuxer 现有的 HeartbeatService 负责；iLoaderX 强调同一
//      pairing 只能有一个 heartbeat，因此这里不再开第二个 RSD heartbeat。
//   3) SLtool 部署目标 iOS 26+，不写任何低版本分支。
//

import Foundation
import IDevice
import Darwin
import DeviceGatewayAPI
import MinimuxerCommon

// MARK: - GDB remote serial protocol

/// debugserver 在 arm64 上使用的 GDB 远程串行协议子集。
enum SLGDBRemote {
    /// debugserver 的 PC 寄存器编号：x0–x28 为 0–28，其后 fp/lr/sp/pc。
    static let pc = 32
    /// iOS arm64 的页大小；区域按页准备。
    static let pageSize: UInt64 = 16_384

    static func hexByte(_ value: UInt8) -> String {
        let digits = String(value, radix: 16)
        return digits.count == 1 ? "0" + digits : digits
    }

    static func checksum(_ data: String) -> String {
        hexByte(data.utf8.reduce(UInt8(0)) { $0 &+ $1 })
    }

    static func frame(_ data: String) -> String {
        "$\(data)#\(checksum(data))"
    }

    /// 寄存器在网络序里是 8 字节小端十六进制。
    static func littleEndianHex(_ value: UInt64) -> String {
        (0..<8).map { hexByte(UInt8(truncatingIfNeeded: value >> (8 * UInt64($0)))) }.joined()
    }

    static func littleEndianValue<S: StringProtocol>(_ hex: S) -> UInt64? {
        let digits = Array(hex.utf8)
        guard !digits.isEmpty, digits.count % 2 == 0, digits.count <= 16 else { return nil }
        var value: UInt64 = 0
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else { return nil }
            value |= UInt64(high << 4 | low) << (UInt64(index / 2) * 8)
        }
        return value
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// `brk #imm` 的立即数；其它指令返回 nil。
    static func brkImmediate(_ instruction: UInt32) -> UInt16? {
        guard instruction & 0xFFE0_001F == 0xD420_0000 else { return nil }
        return UInt16(truncatingIfNeeded: instruction >> 5)
    }

    static func pageCount(_ size: UInt64) -> Int {
        size == 0 ? 0 : Int((size - 1) / pageSize + 1)
    }

    /// 在页首写一字节 0x69，即 StikDebug 的 prepare_memory_region。
    static func pageWrite(at address: UInt64) -> String {
        frame("M\(String(address, radix: 16)),1:69")
    }
}

/// debugserver 对 attach / continue 的回答：为何停下、停下线程的寄存器，或已退出。
struct SLGDBStopReply: Equatable {
    enum Reason: Equatable {
        case signal(UInt8)
        case exited(UInt8)
        case killed(UInt8)
    }

    let reason: Reason
    let thread: String?
    let registers: [Int: UInt64]

    init?(_ reply: String) {
        guard let kind = reply.first else { return nil }
        let code = reply.dropFirst().prefix(2)
        guard code.count == 2, let number = UInt8(code, radix: 16) else { return nil }
        var thread: String?
        var registers: [Int: UInt64] = [:]
        switch kind {
        case "W":
            reason = .exited(number)
        case "X":
            reason = .killed(number)
        case "S":
            reason = .signal(number)
        case "T":
            reason = .signal(number)
            for field in reply.dropFirst(3).split(separator: ";") {
                guard let colon = field.firstIndex(of: ":") else { continue }
                let key = field[..<colon]
                let value = field[field.index(after: colon)...]
                if key == "thread" {
                    thread = String(value)
                    continue
                }
                guard key.count <= 2, let register = Int(key, radix: 16),
                      let registerValue = SLGDBRemote.littleEndianValue(value) else { continue }
                registers[register] = registerValue
            }
        default:
            return nil
        }
        self.thread = thread
        self.registers = registers
    }
}

// MARK: - FFI error handling

enum SLTXMInternalError: Error, LocalizedError {
    case ffi(String)
    case attach(String)
    case launch(String)
    case lost(String)
    case unexpected(String)

    var errorDescription: String? {
        switch self {
        case .ffi(let s): return s
        case .attach(let s): return "调试器无法附加：\(s)"
        case .launch(let s): return "无法在调试器下启动应用：\(s)"
        case .lost(let s): return "调试会话中断：\(s)"
        case .unexpected(let s): return "调试器返回异常：\(s)"
        }
    }
}

private func slTakeFFIError(_ err: UnsafeMutablePointer<IdeviceFfiError>?, _ fallback: String) -> String? {
    guard let err else { return nil }
    let code = err.pointee.code
    let sub = err.pointee.sub_code
    let msg = err.pointee.message.flatMap { String(validatingUTF8: $0) } ?? fallback
    idevice_error_free(err)
    return msg.isEmpty ? fallback : "\(msg) (code=\(code), sub=\(sub))"
}

// MARK: - Debug server session

/// 一条 RSD tunnel 上的 debugserver + DVT 会话。所有 FFI 调用是同步阻塞的，
/// 整条会话由单个线程驱动：GDB 是一问一答，两个线程会互相拿走对方的回答。
final class SLTXMDebugSession {
    struct RunningProcess: Equatable {
        let pid: UInt64
        let name: String
        let path: String
    }

    private var remoteServer: OpaquePointer?
    private var processControl: OpaquePointer?
    private var debugProxy: OpaquePointer?
    private var deviceInfo: OpaquePointer?
    private let dvtLock = NSLock()

    private init(remoteServer: OpaquePointer, processControl: OpaquePointer, debugProxy: OpaquePointer) {
        self.remoteServer = remoteServer
        self.processControl = processControl
        self.debugProxy = debugProxy
    }

    deinit { close() }

    static func open(adapter: OpaquePointer, handshake: OpaquePointer) throws -> SLTXMDebugSession {
        var server: OpaquePointer?
        if let err = remote_server_connect_rsd(adapter, handshake, &server) {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "remote_server_connect_rsd failed") ?? "无法连接 DVT")
        }
        guard let server else { throw SLTXMInternalError.ffi("remote server handle was null") }

        var control: OpaquePointer?
        if let err = process_control_new(server, &control) {
            remote_server_free(server)
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "process_control_new failed") ?? "无法创建进程控制")
        }
        guard let control else {
            remote_server_free(server)
            throw SLTXMInternalError.ffi("process control handle was null")
        }

        var proxy: OpaquePointer?
        if let err = debug_proxy_connect_rsd(adapter, handshake, &proxy) {
            process_control_free(control)
            remote_server_free(server)
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "debug_proxy_connect_rsd failed") ?? "无法连接 debugserver")
        }
        guard let proxy else {
            process_control_free(control)
            remote_server_free(server)
            throw SLTXMInternalError.ffi("debug proxy handle was null")
        }
        return SLTXMDebugSession(remoteServer: server, processControl: control, debugProxy: proxy)
    }

    /// 挂起启动应用并返回 PID。kill_existing = true 让 App 从干净状态进入调试器。
    func launchSuspended(bundleID: String) throws -> UInt64 {
        dvtLock.lock()
        defer { dvtLock.unlock() }
        guard let processControl else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        var pid: UInt64 = 0
        let err = bundleID.withCString { id in
            process_control_launch_app(processControl, id, nil, 0, nil, 0, true, true, &pid)
        }
        if let err {
            throw SLTXMInternalError.launch(slTakeFFIError(err, "process_control_launch_app failed") ?? bundleID)
        }
        return pid
    }

    func runningProcesses() throws -> [RunningProcess] {
        dvtLock.lock()
        defer { dvtLock.unlock() }
        guard let remoteServer else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        if deviceInfo == nil {
            var handle: OpaquePointer?
            if let err = device_info_new(remoteServer, &handle) {
                throw SLTXMInternalError.ffi(slTakeFFIError(err, "device_info_new failed") ?? "无法读取进程列表")
            }
            deviceInfo = handle
        }
        guard let deviceInfo else { throw SLTXMInternalError.ffi("device info handle was null") }
        var list: UnsafeMutablePointer<UnsafeMutablePointer<IdeviceRunningProcess>?>?
        var count: UInt = 0
        if let err = device_info_running_processes(deviceInfo, &list, &count) {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "device_info_running_processes failed") ?? "无法读取进程列表")
        }
        defer { device_info_running_processes_free(list, count) }
        guard let list else { return [] }
        return (0..<Int(count)).compactMap { index in
            guard let process = list[index]?.pointee else { return nil }
            return RunningProcess(
                pid: UInt64(process.pid),
                name: process.name.map { String(cString: $0) } ?? "",
                path: process.real_app_name.map { String(cString: $0) } ?? ""
            )
        }
    }

    func kill(pid: UInt64) throws {
        dvtLock.lock()
        defer { dvtLock.unlock() }
        guard let processControl else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        if let err = process_control_kill_app(processControl, pid) {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "process_control_kill_app failed") ?? "无法结束进程")
        }
    }

    func send(_ packet: String) throws -> String? {
        guard let debugProxy else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        guard let command = debugserver_command_new(packet, nil, 0) else {
            throw SLTXMInternalError.ffi("无法构造调试命令 \(packet.prefix(24))")
        }
        defer { debugserver_command_free(command) }
        var response: UnsafeMutablePointer<CChar>?
        let err = debug_proxy_send_command(debugProxy, command, &response)
        defer { if let response { idevice_string_free(response) } }
        if let err {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "debug_proxy_send_command failed") ?? packet.prefix(24) + " 无应答")
        }
        return response.map { String(cString: $0) }
    }

    func sendRaw(_ bytes: [UInt8]) throws {
        guard let debugProxy else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        try bytes.withUnsafeBufferPointer { buffer in
            if let err = debug_proxy_send_raw(debugProxy, buffer.baseAddress, UInt(buffer.count)) {
                throw SLTXMInternalError.ffi(slTakeFFIError(err, "debug_proxy_send_raw failed") ?? "批量写入失败")
            }
        }
    }

    func readResponse() throws -> String? {
        guard let debugProxy else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        var response: UnsafeMutablePointer<CChar>?
        let err = debug_proxy_read_response(debugProxy, &response)
        defer { if let response { idevice_string_free(response) } }
        if let err {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "debug_proxy_read_response failed") ?? "读取应答失败")
        }
        return response.map { String(cString: $0) }
    }

    func sendAck() throws {
        guard let debugProxy else { throw SLTXMInternalError.ffi("调试会话已关闭") }
        if let err = debug_proxy_send_ack(debugProxy) {
            throw SLTXMInternalError.ffi(slTakeFFIError(err, "debug_proxy_send_ack failed") ?? "ACK 失败")
        }
    }

    func setAcknowledgements(_ on: Bool) {
        guard let debugProxy else { return }
        debug_proxy_set_ack_mode(debugProxy, on ? 1 : 0)
    }

    func close() {
        if let debugProxy { debug_proxy_free(debugProxy); self.debugProxy = nil }
        dvtLock.lock()
        // device_info_free 在此 IDevice v0.1.68 二进制里未导出（头文件有声明、库里无符号），
        // 调用会导致 ld: undefined symbol。deviceInfo 句柄依附 remoteServer，随下面的
        // remote_server_free 一起由底层回收；JIT 会话是短生命周期，不单独释放可接受。
        deviceInfo = nil
        if let processControl { process_control_free(processControl); self.processControl = nil }
        if let remoteServer { remote_server_free(remoteServer); self.remoteServer = nil }
        dvtLock.unlock()
    }
}

// MARK: - JIT session runner

/// 一个 App 的 TXM JIT 会话：挂起启动 → attach → 保持连接应答 `brk` → detach。
/// 运行在自己的线程上；`join` 让调用方在需要时等待会话自然结束。
final class SLTXMJITRunner: @unchecked Sendable, SLTXMJITSessionHandle {
    private let bundleID: String
    private let name: String
    private let jitProtocol: SLJITProtocol
    private let adapter: OpaquePointer
    private let handshake: OpaquePointer
    private let onEvent: @Sendable (SLTXMJITEvent) -> Void

    private let lock = NSLock()
    private var debug: SLTXMDebugSession?
    private var pid: UInt64?
    private var quitRequested = false
    private var thread: Thread?

    private static let writesPerRound = 128
    private static let largestRegion: UInt64 = 32 << 30
    private static let largestCopy: UInt64 = 0x40_0000
    /// 进程刚挂起时 attach 可能被系统短暂拒绝，重试次数。
    private static let attachAttempts = 2

    init(bundleID: String, name: String, jitProtocol: SLJITProtocol,
         adapter: OpaquePointer, handshake: OpaquePointer,
         onEvent: @escaping @Sendable (SLTXMJITEvent) -> Void) {
        self.bundleID = bundleID
        self.name = name
        self.jitProtocol = jitProtocol
        self.adapter = adapter
        self.handshake = handshake
        self.onEvent = onEvent
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "sltool.txm-jit"
        thread.qualityOfService = .userInitiated
        self.thread = thread
        thread.start()
    }

    /// 用户主动结束：杀掉 App，会话随即收到退出并收尾。直接 detach 会让 App
    /// 在下一次内存请求时崩溃。
    func stop() {
        lock.lock()
        quitRequested = true
        let debug = self.debug
        let pid = self.pid
        lock.unlock()
        guard let debug, let pid else { return }
        DispatchQueue.global(qos: .userInitiated).async { try? debug.kill(pid: pid) }
    }

    private var isQuitting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return quitRequested
    }

    private func report(_ event: SLTXMJITEvent) {
        onEvent(event)
    }

    private func run() {
        do {
            let summary = try openAndServe()
            report(.phase(.ended))
            report(.finished(summary))
        } catch {
            if isQuitting {
                report(.phase(.ended))
                report(.finished("会话已结束"))
            } else {
                report(.phase(.failed))
                report(.failure(error.localizedDescription))
            }
        }
        lock.lock()
        debug = nil
        lock.unlock()
    }

    private func openAndServe() throws -> String {
        report(.phase(.connecting))
        let debug: SLTXMDebugSession
        do {
            debug = try SLTXMDebugSession.open(adapter: adapter, handshake: handshake)
        } catch {
            throw SLTXMInternalError.ffi("无法打开调试会话：\(error.localizedDescription)")
        }
        defer { debug.close() }
        lock.lock()
        self.debug = debug
        let cancelled = quitRequested
        lock.unlock()
        if cancelled { return "会话已取消" }

        report(.phase(.launching))
        let pid: UInt64
        do {
            pid = try debug.launchSuspended(bundleID: bundleID)
        } catch {
            throw SLTXMInternalError.launch("\(name)：\(error.localizedDescription)")
        }
        lock.lock()
        self.pid = pid
        let quitNow = quitRequested
        lock.unlock()
        if quitNow {
            try? debug.kill(pid: pid)
            return "会话已取消"
        }
        report(.attachedTo(pid))

        report(.phase(.attaching))
        startWithoutAcknowledgements(debug)
        do {
            try attach(pid: pid, debug)
        } catch {
            throw SLTXMInternalError.attach("\(name)：\(error.localizedDescription)")
        }

        guard jitProtocol.staysAttached else {
            detach(debug)
            return "已完成调试附加"
        }

        report(.phase(.attached))
        var regionsLeft = jitProtocol.legacyRegionCount > 0 ? jitProtocol.legacyRegionCount : Int.max
        var unreadable = 0
        var answer = try resume(debug, "c")
        while true {
            guard let stop = SLGDBStopReply(answer) else {
                unreadable += 1
                guard unreadable < 5 else { throw SLTXMInternalError.unexpected(String(answer.prefix(40))) }
                answer = try resume(debug, "c")
                continue
            }
            unreadable = 0
            switch stop.reason {
            case .exited(let status):
                // 45 是 LiveContainer 用 PT_DENY_ATTACH 重启自己的方式。
                if status == 45, !isQuitting {
                    report(.finished("应用正在重启以载入 guest，JIT 会话结束"))
                    return "应用已重启"
                }
                return "\(name) 已退出（状态 \(status)）"
            case .killed(let signal):
                return "\(name) 已结束（信号 \(signal)）"
            case .signal(let signal):
                switch try act(on: stop, signal: signal, debug, regionsLeft: &regionsLeft) {
                case .resume:
                    answer = try resume(debug, "c")
                case .pass(let passedSignal, let thread):
                    answer = try resume(debug, "vCont;S\(SLGDBRemote.hexByte(passedSignal)):\(thread)")
                case .detach:
                    detach(debug)
                    return "已为 \(name) 完成 JIT 内存准备"
                }
            }
        }
    }

    private enum Action {
        case resume
        case pass(signal: UInt8, thread: String)
        case detach
    }

    private func attach(pid: UInt64, _ debug: SLTXMDebugSession) throws {
        let command = "vAttach;\(String(pid, radix: 16))"
        for attempt in 1...SLTXMJITRunner.attachAttempts {
            var answer = try debug.send(command) ?? ""
            while answer.hasPrefix("O"), answer != "OK" {
                answer = try debug.readResponse() ?? ""
            }
            if let stop = SLGDBStopReply(answer) {
                switch stop.reason {
                case .signal: return
                case .exited, .killed: throw SLTXMInternalError.attach(answer)
                }
            }
            if answer.hasPrefix("E") || answer.isEmpty {
                if attempt < SLTXMJITRunner.attachAttempts {
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
                throw SLTXMInternalError.attach(answer.isEmpty ? "无应答" : answer)
            }
            return
        }
    }

    private func startWithoutAcknowledgements(_ debug: SLTXMDebugSession) {
        do {
            try debug.sendAck()
            try debug.sendAck()
            let answer = try debug.send("QStartNoAckMode")
            if answer != "OK" {
                // 与 StikDebug 一致：不因回答异常而中断。
                NSLog("[SLTXMJIT] QStartNoAckMode: \(answer ?? "无应答")")
            }
        } catch {
            NSLog("[SLTXMJIT] QStartNoAckMode 失败，继续：\(error.localizedDescription)")
        }
        debug.setAcknowledgements(false)
    }

    private func detach(_ debug: SLTXMDebugSession) {
        _ = try? debug.send("D")
    }

    private func resume(_ debug: SLTXMDebugSession, _ command: String) throws -> String {
        var answer = try debug.send(command) ?? ""
        while answer.hasPrefix("O"), answer != "OK" {
            answer = try debug.readResponse() ?? ""
        }
        return answer
    }

    private func act(on stop: SLGDBStopReply, signal: UInt8, _ debug: SLTXMDebugSession,
                     regionsLeft: inout Int) throws -> Action {
        guard let thread = stop.thread else { return .resume }
        let registers = Registers(stop: stop, thread: thread, debug: debug)
        guard let pc = try registers.value(SLGDBRemote.pc),
              let immediate = try brkImmediate(at: pc, debug) else {
            return pass(signal, thread)
        }
        switch jitProtocol {
        case .detach:
            return .detach
        case .universal:
            return try universalCall(immediate, signal: signal, pc: pc, registers)
        case .legacy, .maciOS:
            guard immediate == 0x69 else { return pass(signal, thread) }
            let address = try registers.value(0) ?? 0
            let size = try registers.value(1) ?? 0
            if address != 0 {
                try prepareRegion(at: address, size: size, debug)
            }
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            regionsLeft -= 1
            return regionsLeft > 0 ? .resume : .detach
        case .geode:
            return try geodeCall(immediate, signal: signal, pc: pc, registers)
        }
    }

    private func pass(_ signal: UInt8, _ thread: String) -> Action {
        if signal == 0 || signal == UInt8(SIGINT) || signal == UInt8(SIGSTOP) { return .resume }
        return .pass(signal: signal, thread: thread)
    }

    private func universalCall(_ immediate: UInt16, signal: UInt8, pc: UInt64,
                               _ registers: Registers) throws -> Action {
        let debug = registers.debug
        switch immediate {
        case 0xf00d:
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            let call = try registers.value(16) ?? .max
            switch call {
            case 0:
                return .detach
            case 1:
                let requested = try registers.value(0) ?? 0
                let size = try registers.value(1) ?? 0
                guard requested != 0 || size != 0 else { return .resume }
                var address = requested
                if address == 0 {
                    guard let allocated = try allocateExecutable(size: size, debug) else { return .resume }
                    address = allocated
                }
                try prepareRegion(at: address, size: size, debug)
                try registers.set(0, address)
                return .resume
            default:
                // 0x68 脚本、x16=2 脚本以及未知调用：与 iLoaderX 一致跳过。
                return .resume
            }
        case 0x69:
            // Universal 对老协议的调用返回错误码，引导 App 走新协议。
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            try registers.set(0, 0xE000_0069)
            return .resume
        default:
            return pass(signal, registers.thread)
        }
    }

    private func geodeCall(_ immediate: UInt16, signal: UInt8, pc: UInt64,
                           _ registers: Registers) throws -> Action {
        let debug = registers.debug
        switch immediate {
        case 0x69:
            let address = try registers.value(0) ?? 0
            let size = try registers.value(1) ?? 0
            try prepareRegion(at: address, size: size > 0 ? size : 0x10000, debug)
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            return .resume
        case 0x70:
            let destination = try registers.value(0) ?? 0
            let source = try registers.value(1) ?? 0
            let size = try registers.value(2) ?? 0
            if size <= Self.largestCopy {
                try copyCode(from: source, to: destination, size: size, debug)
            }
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            return .resume
        case 0x71:
            try registers.set(SLGDBRemote.pc, pc &+ 4)
            return .detach
        default:
            return pass(signal, registers.thread)
        }
    }

    private func brkImmediate(at pc: UInt64, _ debug: SLTXMDebugSession) throws -> UInt16? {
        let answer = try debug.send("m\(String(pc, radix: 16)),4") ?? ""
        guard answer.utf8.count == 8, let instruction = SLGDBRemote.littleEndianValue(answer) else {
            return nil
        }
        return SLGDBRemote.brkImmediate(UInt32(truncatingIfNeeded: instruction))
    }

    private func prepareRegion(at address: UInt64, size: UInt64, _ debug: SLTXMDebugSession) throws {
        guard size > 0 else { return }
        guard size <= Self.largestRegion, address <= UInt64.max - size else { return }
        let pages = SLGDBRemote.pageCount(size)
        var first = 0
        while first < pages {
            let count = min(Self.writesPerRound, pages - first)
            let packets = (first..<first + count).map { page in
                SLGDBRemote.pageWrite(at: address + UInt64(page) * SLGDBRemote.pageSize)
            }
            try debug.sendRaw(Array(packets.joined().utf8))
            for _ in 0..<count { _ = try debug.readResponse() }
            first += count
        }
        report(.prepared(size))
    }

    private func allocateExecutable(size: UInt64, _ debug: SLTXMDebugSession) throws -> UInt64? {
        let answer = try debug.send("_M\(String(size, radix: 16)),rx") ?? ""
        guard !answer.hasPrefix("E"), let address = UInt64(answer, radix: 16), address != 0 else {
            return nil
        }
        return address
    }

    private func copyCode(from source: UInt64, to destination: UInt64, size: UInt64,
                          _ debug: SLTXMDebugSession) throws {
        let chunk: UInt64 = 0x4000
        var offset: UInt64 = 0
        while offset < size {
            let length = min(chunk, size - offset)
            let bytes = try debug.send("m\(String(source &+ offset, radix: 16)),\(String(length, radix: 16))") ?? ""
            guard bytes.utf8.count == Int(length) * 2, bytes.allSatisfy(\.isHexDigit) else { return }
            let written = try debug.send("M\(String(destination &+ offset, radix: 16)),\(String(length, radix: 16)):\(bytes)")
            guard written == "OK" else { return }
            offset += length
        }
    }

    private struct Registers {
        let stop: SLGDBStopReply
        let thread: String
        let debug: SLTXMDebugSession

        func value(_ number: Int) throws -> UInt64? {
            if let value = stop.registers[number] { return value }
            let answer = try debug.send("p\(String(number, radix: 16));thread:\(thread);") ?? ""
            return SLGDBRemote.littleEndianValue(answer)
        }

        func set(_ number: Int, _ value: UInt64) throws {
            let answer = try debug.send(
                "P\(String(number, radix: 16))=\(SLGDBRemote.littleEndianHex(value));thread:\(thread);")
            if answer != "OK" {
                NSLog("[SLTXMJIT] 设置寄存器 \(number) 失败：\(answer ?? "无应答")")
            }
        }
    }
}
