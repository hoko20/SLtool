import Foundation
import WebKit
import CryptoKit
import UIKit

/// SAP 签名运行时错误。只带固定的安全 token 与阶段码，不含 URL/凭据/任意 JS 文本。
enum SLSAPRuntimeError: Error, LocalizedError, Equatable {
    case jsFailure(stage: Int, token: String)
    case emptyResult
    case webProcessTerminated
    case loadTimeout
    case executionTimeout

    var diagnosticCode: String {
        switch self {
        case .jsFailure(let stage, let token): return "error=sap-\(token); sap_stage=\(stage)"
        case .emptyResult: return "error=sap-empty-result"
        case .webProcessTerminated: return "error=sap-web-terminated"
        case .loadTimeout: return "error=sap-load-timeout"
        case .executionTimeout: return "error=sap-exec-timeout"
        }
    }

    var errorDescription: String? {
        switch self {
        case .jsFailure: return "验证未完成，请检查网络后重试"
        case .emptyResult: return "验证结果为空，请重试"
        case .webProcessTerminated: return "验证意外中断，请重试"
        case .loadTimeout: return "本地验证环境加载超时，请重试。"
        case .executionTimeout: return "验证已超过 3 分钟，已停止本次操作。请保持应用在前台后重试。"
        }
    }

    static func classify(_ error: Error, stage: Int) -> SLSAPRuntimeError {
        if let existing = error as? SLSAPRuntimeError { return existing }
        let ns = error as NSError
        let raw = [ns.userInfo["WKJavaScriptExceptionMessage"] as? String, ns.localizedDescription]
            .compactMap { $0 }.joined(separator: " ").lowercased()
        let token: String
        if raw.contains("setup certificate") { token = "cert-fetch" }
        else if raw.contains("sap setup request failed") { token = "setup-http" }
        else if raw.contains("load sap wasm failed") { token = "wasm-fetch" }
        else if raw.contains("sap wasm initialization timed out") { token = "wasm-timeout" }
        else if raw.contains("unicorn") { token = "unicorn" }
        else if raw.contains("go wasm runtime") { token = "go-runtime" }
        else if raw.contains("load script failed") { token = "script-load" }
        else if raw.contains("out of memory") || raw.contains("wasm memory") || raw.contains("heap") { token = "oom" }
        else if raw.contains("compileerror") || raw.contains("linkerror") || raw.contains("webassembly") { token = "wasm-runtime" }
        else if raw.contains("typeerror") { token = "js-type" }
        else if raw.contains("rangeerror") { token = "js-range" }
        else if raw.contains("syntaxerror") { token = "js-syntax" }
        else if raw.contains("referenceerror") { token = "js-ref" }
        else if raw.contains("failed to fetch") || raw.contains("load failed") || raw.contains("networkerror") { token = "fetch" }
        else if ns.domain == "WKErrorDomain" || ns.domain == "WebKitErrorDomain" { token = "wk-\(ns.code)" }
        else if ns.domain == NSURLErrorDomain { token = "url-\(ns.code)" }
        else { token = "js-\(ns.code)" }
        return .jsFailure(stage: stage, token: token)
    }
}

/// SAP 设备验证签名器（从 iPadn SAPSigner 精简移植）。
/// 在 WKWebView 里加载本地运行时（sap.wasm），对登录 body 生成 X-Apple-ActionSignature，
/// 并提供 X-Apple-AMD 设备证明的读取/供给/重置。串行执行，复用已热的 WebView。
@MainActor
final class SLSAPSigner: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = SLSAPSigner()

    private let server = SLStoreLoopbackServer()
    private var operationID: UUID?
    private var navigation: CheckedContinuation<Void, Error>?
    private var evaluation: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var terminalError: Error?
    private var signatureCache: [String: String] = [:]
    private var kbCache: [String: String] = [:]
    private var storeProofRecords: [String: SLStoreProofRecord]?
    private var cacheRevision = UUID()
    private var currentWebView: WKWebView?
    private var reusableWebView: WKWebView?
    private var reusableBase: URL?
    private var idleTimeout: Task<Void, Never>?
    private var waiters: [Waiter] = []
    private static let idleKeepSeconds: UInt64 = 300

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private override init() {
        super.init()
    }

    /// 对登录 body 生成签名。cacheSignature=false：登录签名每次都要新鲜的设备证明。
    func sign(_ data: Data, guid: String, useCache: Bool, cacheSignature: Bool = true) async throws -> String {
        let key = guid + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try Task.checkCancellation()
        if useCache, cacheSignature, let cached = signatureCache[key] { return cached }
        let revision = cacheRevision
        let result = try await execute(title: "验证请求", script: """
            reportStage(1);
            await sapInitialize(guid, {proxyURL: proxy});
            try { reportStage(2); return await sapSign(body); }
            finally { await sapClose(); }
            """, arguments: ["guid": guid, "body": data.base64EncodedString()], reuseRuntime: useCache)
        if useCache, cacheSignature, revision == cacheRevision {
            if signatureCache.count >= 128 { signatureCache.removeAll() }
            signatureCache[key] = result
        }
        return result
    }

    func kbsync(guid: String, dsid: String, useCache: Bool) async throws -> String {
        guard guid.count == 12, guid.allSatisfy(\.isHexDigit), let value = UInt64(dsid), value > 0 else {
            throw SLToolError.message("设备标识或账号标识无效，请重新登录")
        }
        try Task.checkCancellation()
        let key = guid + ":" + dsid
        if useCache, let cached = kbCache[key] { return cached }
        let revision = cacheRevision
        let result = try await execute(title: "准备下载", script: """
            reportStage(1);
            await loadSapSigner();
            reportStage(2);
            return await sapGenerateKBSync(guid, dsid);
            """, arguments: ["guid": guid, "dsid": dsid], reuseRuntime: useCache)
        if useCache, revision == cacheRevision { kbCache[key] = result }
        return result
    }

    private struct StoreStatePayload: Codable {
        var identifier: String
        var files: [String: String]
    }
    private struct StoreProofPayload: Decodable {
        var provisioned: Bool
        var headers: [String: String]?
        var state: StoreStatePayload
    }

    private static func normalizedStoreGUID(_ guid: String) throws -> String {
        let cleaned = guid.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "").uppercased()
        guard cleaned.count == 12, cleaned.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw SLToolError.message("设备标识无效")
        }
        return cleaned
    }

    private static func derivedStoreIdentifier(guid: String) -> String {
        let digest = SHA256.hash(data: Data(("SLtool-store-id:" + guid).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomStoreIdentifier() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    private func currentStoreRecords() -> [String: SLStoreProofRecord] {
        if let loaded = storeProofRecords { return loaded }
        let loaded = SLStoreProofStore.load()
        storeProofRecords = loaded
        return loaded
    }

    private func record(for normalizedGUID: String) -> SLStoreProofRecord {
        if let existing = currentStoreRecords()[normalizedGUID],
           existing.identifier.count == 16,
           existing.identifier.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            return existing
        }
        return SLStoreProofRecord(identifier: Self.derivedStoreIdentifier(guid: normalizedGUID), files: [:])
    }

    private func saveRecord(_ record: SLStoreProofRecord, for normalizedGUID: String) {
        var all = currentStoreRecords()
        var updated = record
        updated.updatedAt = Date()
        all[normalizedGUID] = updated
        storeProofRecords = all
        SLStoreProofStore.save(all)
    }

    func storeProofHeaders(guid: String, useCache: Bool) async throws -> [String: String]? {
        let normalized = try Self.normalizedStoreGUID(guid)
        try Task.checkCancellation()
        let existing = record(for: normalized)
        guard !existing.files.isEmpty else { return nil }
        let stateData = try JSONEncoder().encode(StoreStatePayload(identifier: existing.identifier, files: existing.files))
        guard let stateJSON = String(data: stateData, encoding: .utf8) else { return nil }
        let output = try await execute(title: "验证设备", script: """
            reportStage(1);
            reportStage(2);
            return await sapStoreProofHeaders(state, {proxyURL: proxy});
            """, arguments: ["state": stateJSON], reuseRuntime: useCache)
        let payload = try JSONDecoder().decode(StoreProofPayload.self, from: Data(output.utf8))
        if payload.state.identifier != existing.identifier || payload.state.files != existing.files {
            saveRecord(SLStoreProofRecord(identifier: payload.state.identifier, files: payload.state.files), for: normalized)
        }
        guard payload.provisioned,
              let headers = payload.headers,
              let otp = headers["X-Apple-AMD"], !otp.isEmpty,
              let mid = headers["X-Apple-AMD-M"], !mid.isEmpty else { return nil }
        return ["X-Apple-AMD": otp, "X-Apple-AMD-M": mid]
    }

    func provisionStoreProof(challenge: String, guid: String, useCache: Bool) async throws -> [String: String] {
        let normalized = try Self.normalizedStoreGUID(guid)
        guard !challenge.isEmpty else { throw SLToolError.message("设备验证参数无效，请稍后重试") }
        try Task.checkCancellation()
        let current = record(for: normalized)
        let stateData = try JSONEncoder().encode(StoreStatePayload(identifier: current.identifier, files: current.files))
        guard let stateJSON = String(data: stateData, encoding: .utf8) else {
            throw SLToolError.message("设备验证状态编码失败")
        }
        let output = try await execute(title: "验证设备", script: """
            reportStage(1);
            reportStage(2);
            return await sapStoreProvision(state, challenge, guid, {proxyURL: proxy});
            """, arguments: ["state": stateJSON, "challenge": challenge, "guid": normalized], reuseRuntime: useCache)
        let payload = try JSONDecoder().decode(StoreProofPayload.self, from: Data(output.utf8))
        guard payload.provisioned,
              let headers = payload.headers,
              let otp = headers["X-Apple-AMD"], !otp.isEmpty,
              let mid = headers["X-Apple-AMD-M"], !mid.isEmpty else {
            throw SLToolError.message("设备验证未完成，请稍后重试")
        }
        saveRecord(SLStoreProofRecord(identifier: payload.state.identifier, files: payload.state.files), for: normalized)
        return ["X-Apple-AMD": otp, "X-Apple-AMD-M": mid]
    }

    func resetStoreProof(guid: String) {
        guard let normalized = try? Self.normalizedStoreGUID(guid) else { return }
        saveRecord(SLStoreProofRecord(identifier: Self.randomStoreIdentifier(), files: [:]), for: normalized)
    }

    func clearCache() {
        cacheRevision = UUID()
        signatureCache.removeAll()
        kbCache.removeAll()
        discardIdleRuntime()
    }

    private enum RuntimeRetry: Error { case coldStart }

    func execute(title: String, script: String, arguments: [String: Any], timeoutSeconds: UInt64 = 180, reuseRuntime: Bool = true) async throws -> String {
        do {
            return try await executeAttempt(title: title, script: script, arguments: arguments, timeoutSeconds: timeoutSeconds, reuseRuntime: reuseRuntime)
        } catch {
            try Task.checkCancellation()
            if error is RuntimeRetry {
                return try await executeAttempt(title: title, script: script, arguments: arguments, timeoutSeconds: timeoutSeconds, reuseRuntime: false)
            }
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && (ns.code == NSURLErrorCannotConnectToHost || ns.code == NSURLErrorNetworkConnectionLost) {
                LogStore.shared.warn("SAP loopback error (\(ns.code)), resetting server and retrying")
                await server.reset()
                discardIdleRuntime()
                return try await executeAttempt(title: title, script: script, arguments: arguments, timeoutSeconds: timeoutSeconds, reuseRuntime: false)
            }
            throw error
        }
    }

    private func executeAttempt(title: String, script: String, arguments: [String: Any], timeoutSeconds: UInt64, reuseRuntime: Bool) async throws -> String {
        try await acquireTurn()
        let id = UUID(); operationID = id; terminalError = nil
        let revision = cacheRevision
        var succeeded = false
        idleTimeout?.cancel(); idleTimeout = nil
        defer { release(id: id, reuse: reuseRuntime && succeeded && cacheRevision == revision) }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await server.start()
            try checkActive(id)
            guard let base = server.baseURL else { throw SLToolError.message("暂时无法完成验证，请重试") }
            let web: WKWebView
            let warm = reuseRuntime && reusableBase == base && reusableWebView != nil
            if warm, let saved = reusableWebView { web = saved }
            else {
                let config = WKWebViewConfiguration()
                config.websiteDataStore = .nonPersistent()
                web = WKWebView(frame: .zero, configuration: config)
            }
            currentWebView = web
            reusableWebView = nil; reusableBase = nil
            web.configuration.userContentController.add(self, name: "progress")
            web.navigationDelegate = self
            if !warm {
                let loadTimeout = max(45, min(timeoutSeconds, 90))
                armTimeout(id: id, seconds: loadTimeout, error: SLSAPRuntimeError.loadTimeout)
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    navigation = continuation
                    web.load(URLRequest(url: base.appendingPathComponent("runtime/index.html")))
                }
            }
            try checkActive(id)
            armTimeout(id: id, seconds: timeoutSeconds, error: SLSAPRuntimeError.executionTimeout)
            var values = arguments
            values["proxy"] = base.appendingPathComponent("proxy").absoluteString
            let result: String
            do {
                result = try await withCheckedThrowingContinuation { continuation in
                    evaluation = continuation
                    web.callAsyncJavaScript(script, arguments: values, in: nil, in: .page) { [weak self] result in
                        Task { @MainActor in
                            guard let self, self.operationID == id, let continuation = self.evaluation else { return }
                            self.evaluation = nil
                            switch result {
                            case .success(let value):
                                if let text = value as? String, !text.isEmpty { continuation.resume(returning: text) }
                                else { continuation.resume(throwing: SLSAPRuntimeError.emptyResult) }
                            case .failure(let err):
                                continuation.resume(throwing: err)
                            }
                        }
                    }
                }
            } catch {
                try checkActive(id)
                if warm {
                    discardIdleRuntime()
                    throw RuntimeRetry.coldStart
                }
                let classified = SLSAPRuntimeError.classify(error, stage: 2)
                LogStore.shared.error("SAP sign: " + classified.diagnosticCode)
                throw classified
            }
            try checkActive(id)
            succeeded = true
            return result
        } onCancel: { [weak self] in
            Task { @MainActor in self?.stop(id: id, error: CancellationError()) }
        }
    }

    private func acquireTurn() async throws {
        try Task.checkCancellation()
        guard operationID != nil || !waiters.isEmpty else { return }
        let ticket = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append(Waiter(id: ticket, continuation: continuation))
                if operationID == nil { handOver() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.waiters.firstIndex(where: { $0.id == ticket }) else { return }
                self.waiters.remove(at: index).continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func handOver() {
        guard operationID == nil, !waiters.isEmpty else { return }
        operationID = UUID()
        waiters.removeFirst().continuation.resume()
    }

    private func checkActive(_ id: UUID) throws {
        try Task.checkCancellation()
        if let terminalError { throw terminalError }
        guard operationID == id else { throw CancellationError() }
    }

    private func armTimeout(id: UUID, seconds: UInt64, error: SLSAPRuntimeError) {
        timeout?.cancel()
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: seconds * 1_000_000_000) } catch { return }
            LogStore.shared.error("SAP sign: " + error.diagnosticCode)
            self?.stop(id: id, error: error)
        }
    }

    private func stop(id: UUID, error: Error) {
        guard operationID == id else { return }
        terminalError = error
        let nav = navigation; navigation = nil
        nav?.resume(with: .failure(error))
        let eval = evaluation; evaluation = nil
        eval?.resume(throwing: error)
        timeout?.cancel()
        currentWebView?.stopLoading()
        currentWebView?.loadHTMLString("<!doctype html><title>Stopped</title>", baseURL: nil)
    }

    func cancel() {
        if let id = operationID { stop(id: id, error: CancellationError()) }
    }

    private func release(id: UUID, reuse: Bool) {
        guard operationID == id else { return }
        timeout?.cancel(); timeout = nil
        let nav = navigation; navigation = nil
        nav?.resume(with: .failure(CancellationError()))
        let eval = evaluation; evaluation = nil
        eval?.resume(with: .failure(CancellationError()))
        let web = currentWebView
        web?.configuration.userContentController.removeScriptMessageHandler(forName: "progress")
        web?.stopLoading(); web?.navigationDelegate = nil
        if reuse, let web, UIApplication.shared.applicationState != .background {
            reusableWebView = web
            reusableBase = server.baseURL
            idleTimeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: Self.idleKeepSeconds * 1_000_000_000) } catch { return }
                self?.discardIdleRuntime()
            }
        } else { reusableWebView = nil; reusableBase = nil }
        currentWebView = nil
        operationID = nil; terminalError = nil
        handOver()
    }

    private func discardIdleRuntime() {
        guard operationID == nil else { return }
        idleTimeout?.cancel(); idleTimeout = nil
        reusableWebView?.stopLoading(); reusableWebView = nil; reusableBase = nil
    }

    // MARK: - WKWebView 回调

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard operationID != nil, let index = message.body as? Int, (1...2).contains(index) else { return }
        LogStore.shared.info("SAP 验证阶段 \(index)/2")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === currentWebView, terminalError == nil, navigation != nil else { return }
        let nav = self.navigation; self.navigation = nil
        nav?.resume(with: .success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nav = self.navigation; self.navigation = nil
        nav?.resume(with: .failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nav = self.navigation; self.navigation = nil
        nav?.resume(with: .failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard let id = operationID else { return }
        LogStore.shared.error("SAP sign: " + SLSAPRuntimeError.webProcessTerminated.diagnosticCode)
        stop(id: id, error: SLSAPRuntimeError.webProcessTerminated)
    }
}
