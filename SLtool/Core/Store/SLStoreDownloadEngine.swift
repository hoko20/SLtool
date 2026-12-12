import Foundation
import UIKit
import ZIPFoundation

/// 下载字节进度。百分比、已下载字节、总字节、瞬时速度都来自 URLSession 的真实回调。
struct SLIPADownloadProgress: Sendable {
    let fraction: Double?
    let received: Int64
    let expected: Int64
    let bytesPerSecond: Int64
    var finished: Bool = false
}

/// 分段下载的并发进度回调会来自多个 task，用锁保护的速度采样器，避免捕获局部 var 的数据竞争。
private final class SLSpeedMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBytes: Int64 = 0
    private var lastTime = Date()
    private var bps: Int64 = 0

    func sample(_ received: Int64) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        let dt = now.timeIntervalSince(lastTime)
        if dt >= 0.5 {
            bps = max(0, Int64(Double(received - lastBytes) / max(dt, 0.001)))
            lastBytes = received
            lastTime = now
        }
        return bps
    }
}

/// URLSession 下载任务的系统级落盘 + 进度回调。
///
/// 之前使用 `URLSession.bytes` 逐字节 `Data.append(UInt8)`，65 MB 包要执行 6500 万次
/// Swift 循环与 IO 判断，真机上只有几个百分点/分钟。这里对齐 ipadn 的做法，改用
/// `URLSessionDownloadTask`：系统负责写临时文件，delegate 按网络缓冲区回调字节进度，
/// 不再在 App 内逐字节拷贝。
private final class SLIPADownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let declaredSize: Int64
    private let progressHandler: (SLIPADownloadProgress) -> Void
    private let lock = NSLock()

    private var settled = false
    private var copiedLocation: URL?
    private var completion: ((Result<URL, Error>) -> Void)?
    private var httpError: Error?
    private var lastSpeedSample = Date.distantPast
    private var lastSpeedBytes: Int64 = 0
    private var lastPublish = Date.distantPast
    private var bytesPerSecond: Int64 = 0

    init(destination: URL, declaredSize: Int64,
         progressHandler: @escaping (SLIPADownloadProgress) -> Void) {
        self.destination = destination
        self.declaredSize = declaredSize
        self.progressHandler = progressHandler
    }

    func setCompletion(_ handler: @escaping (Result<URL, Error>) -> Void) {
        lock.lock()
        completion = handler
        lock.unlock()
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        if code < 400 {
            // Apple 的下载链接常 302/307 跳转到 CDN，必须放行使 URLSession 自动跟随。
            // 旧逻辑只放行 2xx，会把重定向当成失败直接 cancel。
            completionHandler(.allow)
        } else {
            lock.lock()
            httpError = SLStoreDownloadEngine.DownloadError.message("下载 IPA 失败（HTTP \(code)）")
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let now = Date()
        var shouldPublish = false
        var speed: Int64 = 0
        lock.lock()
        let elapsed = now.timeIntervalSince(lastSpeedSample)
        if elapsed >= 0.5 {
            speed = max(0, Int64(Double(totalBytesWritten - lastSpeedBytes) / max(elapsed, 0.001)))
            bytesPerSecond = speed
            lastSpeedSample = now
            lastSpeedBytes = totalBytesWritten
        } else {
            speed = bytesPerSecond
        }
        if now.timeIntervalSince(lastPublish) >= 0.1 {
            lastPublish = now
            shouldPublish = true
        }
        lock.unlock()

        guard shouldPublish else { return }
        // Apple dispatch 通常会给出 file-size；网络层有时返回 -1，优先用已声明的大小。
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : declaredSize
        let fraction: Double? = expected > 0 ? min(1, max(0, Double(totalBytesWritten) / Double(expected))) : nil
        progressHandler(SLIPADownloadProgress(fraction: fraction,
                                               received: totalBytesWritten,
                                               expected: expected,
                                               bytesPerSecond: speed))
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.copyItem(at: location, to: destination)
            lock.lock()
            copiedLocation = destination
            lock.unlock()
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let responseError = httpError
        lock.unlock()
        if let responseError {
            finish(.failure(responseError))
            return
        }
        if let error {
            let ns = error as NSError
            if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
                finish(.failure(SLStoreDownloadEngine.DownloadError.cancelled))
            } else {
                finish(.failure(error))
            }
            return
        }
        lock.lock()
        let copied = copiedLocation
        lock.unlock()
        if let copied {
            finish(.success(copied))
        } else {
            finish(.failure(SLStoreDownloadEngine.DownloadError.message("系统下载完成但没有拿到 IPA 文件")))
        }
    }

    private func copiedSize() -> Int64 {
        lock.lock()
        let location = copiedLocation
        lock.unlock()
        guard let location,
              let attributes = try? FileManager.default.attributesOfItem(atPath: location.path),
              let size = attributes[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !settled else { lock.unlock(); return }
        settled = true
        let handler = completion
        completion = nil
        lock.unlock()
        if case .success = result {
            // 保证 UI 停在 100%，随后由 finalize 阶段接管状态文案。
            let expected = declaredSize > 0 ? declaredSize : copiedSize()
            progressHandler(SLIPADownloadProgress(fraction: 1, received: expected,
                                                   expected: expected, bytesPerSecond: 0,
                                                   finished: true))
        }
        handler?(result)
    }
}

/// 取消回调可能在任意线程触发，单独用锁保存 URLSessionTask。
private final class SLURLSessionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelRequested = false

    func set(_ task: URLSessionDownloadTask) {
        lock.lock()
        self.task = task
        let shouldCancel = cancelRequested
        lock.unlock()
        if shouldCancel { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

/// 商店 IPA 下载引擎（从 iPadn AppleService 的下载链精简移植）。
///
/// 链路：账号鉴权头 → kbsync 设备签名 → download dispatch（带 X-Apple-AMD 设备证明）
/// → songList 解析出下载 URL + sinfs + metadata → 若未持有许可先 buyProduct 领取
/// → 下载 IPA → 注入 iTunesMetadata.plist / sinfs → 落盘 AppPaths.storeIPAs。
///
/// 复用已移植的 SLSAPSigner(kbsync/storeProof/sign)、SLStoreHTTPClient、SLAppleAuthentication。
@MainActor
final class SLStoreDownloadEngine {
    static let shared = SLStoreDownloadEngine()
    private init() {}

    // MARK: - 对外模型

    enum Stage: String {
        case preparing = "准备下载"
        case license = "获取下载许可"
        case dispatch = "解析下载信息"
        case downloading = "下载 IPA"
        case finalizing = "写入授权信息"
        case done = "完成"
    }

    enum DownloadError: LocalizedError {
        case reauthenticationRequired
        case verificationRequired
        case notOwned
        case cancelled
        case message(String)

        var errorDescription: String? {
            switch self {
            case .reauthenticationRequired:
                return "下载账号的登录已过期，请到「商店 → 下载账号 → 登录新账号」用同一 Apple ID 重新登录后再下载（签名账号不受影响）。"
            case .verificationRequired:
                return "下载账号需要验证码验证：请到「商店 → 下载账号 → 登录新账号」用同一 Apple ID 重新登录并完成验证码，再重试下载。"
            case .notOwned:
                return "当前下载账号未拥有此应用。请先用该账号在系统 App Store 获取一次。"
            case .cancelled: return "已取消下载"
            case .message(let m): return m
            }
        }
    }

    /// 下载进度：百分比、已下载字节、总字节、实时速度。
    typealias ProgressHandler = (SLIPADownloadProgress) -> Void
    typealias StageHandler = (Stage) -> Void

    struct DownloadedIPA: Sendable, Equatable {
        let fileURL: URL
        let appID: String
        let version: String
        let bundleID: String
        let displayName: String
        let size: Int64
    }

    /// 下载诊断（脱敏）：便于真机定位失败在哪一步。
    private(set) var lastDiagnostic = ""

    // MARK: - 主入口

    /// 下载指定 App（可选历史版本）。返回落盘后的 IPA 路径。
    /// - Parameters:
    ///   - appID: 数字 App ID
    ///   - versionID: 历史版本 externalVersionID，nil 表示最新版
    ///   - account: 当前登录的商店账号（须有有效会话）
    ///   - onStage: 阶段回调
    ///   - onProgress: 下载进度回调
    func download(appID: String, versionID: String?, account: StoreAccount,
                  onStage: (Stage) -> Void,
                  onProgress: ProgressHandler? = nil) async throws -> DownloadedIPA {
        lastDiagnostic = "stage=prepare"
        guard !Task.isCancelled else { throw DownloadError.cancelled }
        guard appID.allSatisfy({ $0.isASCII && $0.isNumber }), UInt64(appID) != nil else {
            throw DownloadError.message("应用 ID 无效")
        }
        if let versionID {
            guard versionID.allSatisfy({ $0.isASCII && $0.isNumber }), UInt64(versionID) != nil else {
                throw DownloadError.message("版本 ID 无效")
            }
        }
        guard account.hasValidSession else { throw DownloadError.reauthenticationRequired }

        onStage(.preparing)
        _ = try await StoreAuthEngine.shared.ensureRuntime { _ in }
        let deviceID = StoreAuthEngine.deviceGUID
        var activeAccount = account

        // 1) 拿下载信息（内含许可缺失时的自动领取与会话过期时的重登提示）
        onStage(.dispatch)
        lastDiagnostic = "stage=dispatch"
        let asset = try await fetchAsset(appID: appID, versionID: versionID,
                                         account: activeAccount, guid: deviceID)
        activeAccount = asset.account

        // 2) 下载 IPA 明文包到临时文件
        onStage(.downloading)
        lastDiagnostic = "stage=download; bytes=\(asset.fileSize)"
        let tempIPA = try await downloadIPA(from: asset.url, expectedSize: asset.fileSize,
                                            appID: asset.appID, versionID: asset.externalVersionID,
                                            onProgress: onProgress)

        // 3) 注入授权信息（iTunesMetadata.plist + sinfs）并原子落盘
        onStage(.finalizing)
        lastDiagnostic = "stage=finalize"
        let result = try await finalize(ipa: tempIPA, asset: asset, account: activeAccount)

        lastDiagnostic += "; result=ok; file=\(result.fileURL.lastPathComponent)"
        onStage(.done)
        return result
    }

    // MARK: - 下载信息结构

    private struct DownloadAsset {
        let appID: String
        let bundleID: String
        let version: String
        let displayName: String
        let url: URL
        let sinfs: [Data]
        let metadata: [String: Any]
        let fileSize: Int64
        let externalVersionID: String
        let platform: String
        var account: StoreAccount
    }

    // MARK: - fetchAsset：拿下载 URL / sinfs / metadata

    private func fetchAsset(appID: String, versionID: String?, account: StoreAccount,
                            guid: String, fallback: Bool = false, refreshed: Bool = false,
                            purchased: Bool = false, postPurchaseRetries: Int = 0) async throws -> DownloadAsset {
        try Task.checkCancellation()
        guard account.hasValidSession else { throw DownloadError.reauthenticationRequired }

        let root = fallback
            ? "https://downloaddispatch.itunes.apple.com/up/backgroundUpdateProduct"
            : "https://downloaddispatch.itunes.apple.com/WebObjects/DownloadDispatch.woa/wa/ent/download"
        var payload: [String: Any] = [
            "guid": guid,
            "salableAdamId": NSNumber(value: UInt64(appID) ?? 0),
            "serialNumber": "0"
        ]
        if let versionID {
            payload[fallback ? "appExtVrsId" : "externalVersionId"] = versionID
        }
        if !fallback {
            let kbsync = try await signer().kbsync(guid: guid, dsid: account.dsid, useCache: true)
            payload["kbsync"] = kbsync
        }
        let requestURL = URL(string: root + "?guid=" + guid)!
        let (raw, response) = try await storePlist(
            requestURL,
            body: try SLStoreHTTPClient.encodePlist(payload),
            headers: authHeaders(account),
            guid: guid,
            account: account
        )
        let failure = plistString(raw["failureType"])
        lastDiagnostic = "stage=dispatch; failure=\(failure.isEmpty ? "-" : failure); fallback=\(fallback)"

        if Self.requiresReauthentication(raw) { throw DownloadError.verificationRequired }
        if Self.isSessionExpired(failure) {
            // 2034/2042/1008 = 令牌过期或设备验证失效。对齐 ipadn 的 refresh：
            // 用本地保存的 Apple ID 密码静默重登换令牌，成功只重试一次；失败再要求用户介入。
            if refreshed { throw DownloadError.reauthenticationRequired }
            let fresh = try await refreshSession(account)
            return try await fetchAsset(appID: appID, versionID: versionID, account: fresh, guid: guid,
                                        fallback: fallback, refreshed: true, purchased: purchased,
                                        postPurchaseRetries: postPurchaseRetries)
        }

        if failure == "9610" && !purchased {
            // 未持有许可：用当前有效会话领取免费许可，不触发重新登录。
            guard let updated = try await acquireFreeApp(appID, account: account, guid: guid,
                                                         refreshed: refreshed) else {
                throw DownloadError.notOwned
            }
            return try await fetchAsset(appID: appID, versionID: versionID, account: updated, guid: guid,
                                        fallback: fallback, refreshed: refreshed, purchased: true,
                                        postPurchaseRetries: Self.maxPostPurchaseRetries)
        }
        // 领取后 Apple 侧授权传播有 0.5-2s 延迟，重试几次。
        if failure == "9610" && purchased && postPurchaseRetries > 0 {
            let delay = Self.postPurchaseDelay(retriesRemaining: postPurchaseRetries)
            try await Task.sleep(nanoseconds: delay)
            try Task.checkCancellation()
            return try await fetchAsset(appID: appID, versionID: versionID, account: account, guid: guid,
                                        fallback: fallback, refreshed: refreshed, purchased: true,
                                        postPurchaseRetries: postPurchaseRetries - 1)
        }
        if failure == "9610" { throw DownloadError.notOwned }
        if let appleError = SLStoreHTTPClient.appleFailure(raw) { throw appleError }

        guard let song = (raw["songList"] as? [[String: Any]])?.first else {
            if !fallback {
                return try await fetchAsset(appID: appID, versionID: versionID, account: account, guid: guid,
                                            fallback: true, refreshed: refreshed, purchased: purchased,
                                            postPurchaseRetries: postPurchaseRetries)
            }
            throw DownloadError.message("Apple 没有返回该版本的下载信息")
        }
        guard let url = URL(string: plistString(song["URL"])), url.scheme?.lowercased() == "https",
              var metadata = song["metadata"] as? [String: Any] else {
            throw DownloadError.message("暂时无法下载，请稍后重试")
        }

        let externalID = plistString(metadata["softwareVersionExternalIdentifier"])
        if let requested = versionID, !externalID.isEmpty, externalID != requested {
            throw DownloadError.message("所选版本暂时无法下载，请换个版本重试")
        }
        let rawSinfs = song["sinfs"] as? [[String: Any]] ?? []
        let sinfs = try Self.parseSinfs(rawSinfs)
        metadata = Self.purchaseMetadata(metadata, account: account, appID: appID,
                                         purchaseDate: song["purchaseDate"] as? Date ?? Date())
        let assetInfo = song["asset-info"] as? [String: Any]
        let fileSize = (assetInfo?["file-size"] as? NSNumber)?.int64Value ?? 0
        let shortVersion = plistString(metadata["bundleShortVersionString"])
        let buildVersion = plistString(metadata["bundleVersion"])
        let version = shortVersion.isEmpty ? buildVersion : shortVersion

        // Apple 会在 store 响应里刷新 cookie，合并回账号避免会话变陈旧。
        let merged = Self.absorbCookies(from: response, into: account)
        if merged.cookie != account.cookie { persist(merged) }

        return DownloadAsset(
            appID: plistString(song["songId"]).isEmpty ? appID : plistString(song["songId"]),
            bundleID: plistString(metadata["softwareVersionBundleId"]),
            version: version,
            displayName: plistString(metadata["bundleDisplayName"]).isEmpty ? "App" : plistString(metadata["bundleDisplayName"]),
            url: url,
            sinfs: sinfs,
            metadata: metadata,
            fileSize: fileSize,
            externalVersionID: externalID,
            platform: plistString(metadata["software-platform"]),
            account: merged
        )
    }

    // MARK: - 领取免费许可

    /// 返回更新后的账号（可能含 storefront 纠正），nil 表示账号未持有许可（5002 视为已有许可，返回原账号）。
    private func acquireFreeApp(_ appID: String, account: StoreAccount, guid: String,
                                arcade: Bool = false, recovered: Bool = false,
                                refreshed: Bool = false) async throws -> StoreAccount? {
        try Task.checkCancellation()
        let payload: [String: Any] = [
            "appExtVrsId": "0",
            "buyWithoutAuthorization": "true",
            "guid": guid,
            "hasAskedToFulfillPreorder": "true",
            "hasDoneAgeCheck": "true",
            "needDiv": "0",
            "origPage": "Software-\(appID)",
            "origPageLocation": "Buy",
            "price": "0",
            "pricingParameters": arcade ? "GAME" : "STDQ",
            "productType": "C",
            "salableAdamId": appID
        ]
        var headers = authHeaders(account)
        headers["Content-Type"] = "application/x-apple-plist"
        headers.merge(Self.purchaseExtraHeaders(guid: guid, account: account)) { _, new in new }
        let endpoint = Self.buyProductURL(account: account)

        let (raw, _) = try await storePlist(endpoint, body: try SLStoreHTTPClient.encodePlist(payload),
                                            headers: headers, guid: guid, account: account)
        let failure = plistString(raw["failureType"])
        lastDiagnostic = "stage=license; failure=\(failure.isEmpty ? "-" : failure)"

        if Self.isStoreSetupRequired(raw) {
            throw DownloadError.message("请先用此账号在系统 App Store 同意条款并完成账号确认，再回来下载。")
        }
        if Self.requiresReauthentication(raw) { throw DownloadError.verificationRequired }
        if failure == "5002" { return account }  // 已有许可
        if plistString(raw["customerMessage"]) == "Subscription Required" {
            throw DownloadError.message("此应用需订阅 Apple Arcade 后才能下载。")
        }
        if failure == "2059" && !arcade {
            return try await acquireFreeApp(appID, account: account, guid: guid, arcade: true,
                                            recovered: recovered, refreshed: refreshed)
        }
        if Self.isSessionExpired(failure) {
            if refreshed { throw DownloadError.reauthenticationRequired }
            let fresh = try await refreshSession(account)
            return try await acquireFreeApp(appID, account: fresh, guid: guid, arcade: arcade,
                                            recovered: recovered, refreshed: true)
        }
        if let error = SLStoreHTTPClient.appleFailure(raw) { throw error }
        let docType = plistString(raw["jingleDocType"])
        let status = (raw["status"] as? NSNumber)?.intValue ?? 0
        guard docType == "purchaseSuccess", status == 0 else {
            return nil
        }
        return account
    }

    // MARK: - storePlist：带 SAP 设备证明的 plist 请求

    private func storePlist(_ url: URL, body: Data, headers: [String: String],
                            guid: String, account: StoreAccount) async throws -> ([String: Any], HTTPURLResponse) {
        let signer = self.signer()
        let http = SLStoreHTTPClient.shared
        return try await SLAppleAuthentication.withStoreProof(
            endpoint: url,
            baseHeaders: headers,
            loadProof: { try await signer.storeProofHeaders(guid: guid, useCache: true) },
            provisionProof: { challenge in
                try await signer.provisionStoreProof(challenge: challenge, guid: guid, useCache: true)
            },
            resetProof: { await MainActor.run { signer.resetStoreProof(guid: guid) } },
            execute: { headerProvider in
                try await http.plist(
                    url, body: body,
                    headers: try await headerProvider(url),
                    retryTransient: true,
                    refreshHeaders: headerProvider
                )
            }
        )
    }

    // MARK: - IPA 下载（流式）

    private func downloadIPA(from url: URL, expectedSize: Int64,
                             appID: String, versionID: String?,
                             onProgress: ProgressHandler?) async throws -> URL {
        try Task.checkCancellation()
        let settings = StoreSettingsStore.shared.settings
        let fm = FileManager.default
        try? fm.createDirectory(at: AppPaths.storeWork, withIntermediateDirectories: true)
        let staged = AppPaths.storeWork.appendingPathComponent("ipa-\(UUID().uuidString).staged")
        // 关键：staged 就是最终交给 finalize 注入授权并落盘的文件，不能在这里无条件删除。
        // 之前写成 `defer { removeItem(staged) }`，函数返回时先删掉文件，finalize 再打开
        // 到的是空路径，PK 校验必然失败，报「不是有效的 IPA」。现在只在失败/取消时清理，
        // 成功时把文件交给 finalize（它自己有 defer 负责最终清理）。
        var handedOff = false
        defer { if !handedOff { try? fm.removeItem(at: staged) } }

        // ④ 增量更新：本地有同 App 旧包时，只拉 ZIP 变化切片，重组并逐条目校验；
        //    省流量不足 30%、无旧包、CDN 不支持 Range 或校验失败都自动回退，绝不影响正常下载。
        if settings.incrementalUpdate,
           let base = Self.incrementalBase(appID: appID, versionID: versionID) {
            let meter = SLSpeedMeter()
            let result = await SLIncrementalUpdater.update(
                baseURL: base, newURL: url, newSize: expectedSize, appID: appID,
                userAgent: SLStoreHTTPClient.userAgent) { received, total in
                    let speed = meter.sample(received)
                    let fraction: Double? = total > 0 ? min(1, max(0, Double(received) / Double(total))) : nil
                    onProgress?(SLIPADownloadProgress(fraction: fraction, received: received,
                                                       expected: total, bytesPerSecond: speed))
                }
            if case .success(let file) = result {
                handedOff = true
                let size = ((try? fm.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value) ?? 0
                progressDone(onProgress, expected: expectedSize > 0 ? expectedSize : size)
                return file
            }
            // .unavailable / .failed：静默回退下面两种全量下载方式
        }

        // ③ 分段并发下载 + 断点续传：CDN 支持 Range 时走多连接，中断后只补缺失片段。
        //    不支持 Range / 分段失败时静默回退到下面的单连接下载，保证"分段不会让下载变差"。
        if settings.segmentedDownload {
            let meter = SLSpeedMeter()
            let result = await SLSegmentedDownloader.shared.download(
                url: url, destination: staged, expectedSize: expectedSize,
                connections: settings.downloadConnections,
                userAgent: SLStoreHTTPClient.userAgent) { received, total in
                    let speed = meter.sample(received)
                    let fraction: Double? = total > 0 ? min(1, max(0, Double(received) / Double(total))) : nil
                    onProgress?(SLIPADownloadProgress(fraction: fraction, received: received,
                                                       expected: total, bytesPerSecond: speed))
                }
            switch result {
            case .success(let file):
                handedOff = true
                let attrs = try? fm.attributesOfItem(atPath: file.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else { throw DownloadError.message("下载的文件为空") }
                progressDone(onProgress, expected: expectedSize > 0 ? expectedSize : size)
                return file
            case .failure(let error):
                if error is CancellationError { throw DownloadError.cancelled }
                try? fm.removeItem(at: staged)
            case .unsupported:
                try? fm.removeItem(at: staged)
            }
        }

        var request = URLRequest(url: url)
        request.setValue(SLStoreHTTPClient.userAgent, forHTTPHeaderField: "User-Agent")
        // 对齐 ipadn：不要手动设 Accept-Encoding。URLSession 默认 acceptsGzipContent=true，
        // 会自动解压 CDN 返回的 gzip 并剥掉 Content-Encoding；手动设 identity 会让系统
        // 放弃解压，Apple CDN 一旦仍回 gzip，下到的就是 1f 8b 开头而非 PK 的 zip，
        // finalize 校验必然报「不是有效的 IPA」。

        let delegate = SLIPADownloadDelegate(destination: staged, declaredSize: expectedSize) { progress in
            onProgress?(progress)
        }
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = TimeInterval(max(60, settings.timeoutSeconds * 3))
        config.timeoutIntervalForResource = 24 * 3600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        defer { session.invalidateAndCancel() }

        // App 退到后台时给系统一点额外时间把这次 IPA 传输写完；页面退出不影响任务。
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SLtool IPA download") {
            let current = backgroundTask
            if current != .invalid {
                UIApplication.shared.endBackgroundTask(current)
                backgroundTask = .invalid
            }
        }
        defer {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
        }

        let taskBox = SLURLSessionTaskBox()
        let copied: URL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.setCompletion { result in
                    switch result {
                    case .success(let file): continuation.resume(returning: file)
                    case .failure(let error): continuation.resume(throwing: error)
                    }
                }
                let task = session.downloadTask(with: request)
                taskBox.set(task)
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }

        let attrs = try? fm.attributesOfItem(atPath: copied.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { throw DownloadError.message("下载的文件为空") }
        if expectedSize > 0, size < expectedSize / 2 {
            throw DownloadError.message("下载不完整（预期 \(expectedSize) 字节，实际 \(size) 字节），请重试")
        }
        // 成功：文件移交给 finalize，禁用本地清理 defer。
        handedOff = true
        return copied
    }

    // MARK: - 注入授权并落盘

    private func finalize(ipa staged: URL, asset: DownloadAsset,
                          account: StoreAccount) async throws -> DownloadedIPA {
        defer { try? FileManager.default.removeItem(at: staged) }
        let fm = FileManager.default
        try? fm.createDirectory(at: AppPaths.storeIPAs, withIntermediateDirectories: true)

        // 对齐 ipadn PackageService.finish：不靠脆弱的 PK 魔数硬判断，而是直接用
        // ZIPFoundation 打开并做结构校验（含 Payload/*.app/Info.plist 才视为合法 IPA）。
        // 打开失败时再按文件头内容给出细分诊断，方便真机定位。
        guard let archive = Archive(url: staged, accessMode: .update),
              archive.first(where: { entry in
                  let parts = entry.path.split(separator: "/")
                  return parts.count == 3 && parts[0] == "Payload" &&
                         parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
              }) != nil else {
            // 结构校验失败：读文件头做细分诊断。
            var prefix = Data()
            if let probe = try? FileHandle(forReadingFrom: staged) {
                prefix = (try? probe.read(upToCount: 64)) ?? Data()
                try? probe.close()
            }
            let hex = prefix.prefix(8).map { String(format: "%02x", Int($0)) }.joined()
            let fileSize = (try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            lastDiagnostic = "stage=finalize; invalid-ipa; magic=\(hex); size=\(fileSize)"
            if prefix.count >= 2 && prefix[0] == 0x1f && prefix[1] == 0x8b {
                throw DownloadError.message("下载到的是 gzip 压缩包而非 IPA，请重试；若反复出现请到「商店设置」把验证组件地址切回默认后重试")
            }
            let head = String(data: prefix, encoding: .utf8)?
                .trimmingCharacters(in: .controlCharacters).lowercased() ?? ""
            if head.contains("<html") || head.contains("<!doctype") || head.contains("<head") {
                throw DownloadError.message("下载链接返回了网页而非 IPA，通常是登录态失效；请到「下载账号」重新登录后重试")
            }
            if head.contains("<?xml") || head.contains("bplist") || head.contains("failure") {
                throw DownloadError.message("下载链接返回了错误信息而非 IPA，请重试；若反复出现请重新登录下载账号")
            }
            // 区分「文件根本没落盘/为空」和「落盘但不是 zip」，避免再被同一个笼统文案误导。
            if fileSize == 0 {
                throw DownloadError.message("下载文件为空，请重试；若反复失败请检查设备剩余空间")
            }
            throw DownloadError.message("下载的文件不是有效的 IPA 安装包（文件头 \(hex)），请重试")
        }
        // 注入 iTunesMetadata.plist（记录购买者，系统 App Store 才能识别为自有应用）
        let metadataData = try PropertyListSerialization.data(fromPropertyList: asset.metadata, format: .binary, options: 0)
        try Self.replace("iTunesMetadata.plist", data: metadataData, archive: archive, in: AppPaths.storeWork)

        // 注入 sinfs（DRM 授权），按 Manifest.plist 的 SinfPaths 顺序对应
        if !asset.sinfs.isEmpty {
            try injectSinfs(asset.sinfs, archive: archive, in: AppPaths.storeWork)
        }

        let size = (try? staged.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let safeName = Self.safeFileName(asset.displayName)
        let filename = "\(asset.appID)_\(Self.safeFileName(asset.version))_\(UUID().uuidString.prefix(8))_\(safeName).ipa"
        let destination = AppPaths.storeIPAs.appendingPathComponent(filename)
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: staged, to: destination)

        // 给「商店 → 下载任务 → 已下载」留一份轻量索引：只写文本字段，
        // 列文件时不解压、不读 IPA 本体，避免几十 MB 的包反复进出内存。
        StoreDownloadLibrary.writeMetadata(StoreIPAMetadata(
            appID: asset.appID,
            appName: asset.displayName,
            bundleID: asset.bundleID,
            version: asset.version,
            build: plistString(asset.metadata["bundleVersion"]),
            versionID: asset.externalVersionID,
            downloadedAt: Date()
        ), for: destination)

        return DownloadedIPA(fileURL: destination, appID: asset.appID, version: asset.version,
                             bundleID: asset.bundleID, displayName: asset.displayName, size: size)
    }

    private func injectSinfs(_ sinfs: [Data], archive: Archive, in workDir: URL) throws {
        // 优先按 Manifest.plist 的 SinfPaths 逐个注入
        if let manifest = archive.first(where: { entry in
            let parts = entry.path.split(separator: "/")
            return parts.count == 4 && parts[0] == "Payload" && parts[1].hasSuffix(".app") &&
                   parts[2] == "SC_Info" && parts[3] == "Manifest.plist"
        }), let manifestData = try? readSmallPlist(manifest, archive: archive),
           let paths = manifestData["SinfPaths"] as? [String], paths.count == sinfs.count {
            let bundle = String(manifest.path.split(separator: "/")[1])
            var seen = Set<String>()
            for (relative, data) in zip(paths, sinfs) {
                guard !relative.hasPrefix("/"), relative.hasSuffix(".sinf"),
                      Self.isSafeArchivePath(relative) else { continue }
                let full = "Payload/\(bundle)/\(relative)"
                guard Self.isSafeArchivePath(full), seen.insert(full).inserted else { continue }
                try Self.replace(full, data: data, archive: archive, in: workDir)
            }
            return
        }
        // 回退：找到已有 .sinf/.supp 路径替换，或按 CFBundleExecutable 构造
        if let existing = archive.first(where: { entry in
            let parts = entry.path.split(separator: "/")
            return parts.count == 4 && parts[0] == "Payload" && parts[1].hasSuffix(".app") &&
                   parts[2] == "SC_Info" && (parts[3].hasSuffix(".sinf") || parts[3].hasSuffix(".supp"))
        }) {
            var path = existing.path
            if path.hasSuffix(".supp") { path = String(path.dropLast(5)) + ".sinf" }
            try Self.replace(path, data: sinfs[0], archive: archive, in: workDir)
            return
        }
        if let infoEntry = archive.first(where: { entry in
            let parts = entry.path.split(separator: "/")
            return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }), let info = try? readSmallPlist(infoEntry, archive: archive),
           let exe = info["CFBundleExecutable"] as? String {
            let bundle = String(infoEntry.path.split(separator: "/")[1])
            try Self.replace("Payload/\(bundle)/SC_Info/\(exe).sinf", data: sinfs[0], archive: archive, in: workDir)
        }
    }

    private func readSmallPlist(_ entry: Entry, archive: Archive) throws -> [String: Any] {
        let limit = 2 * 1024 * 1024
        var data = Data()
        _ = try archive.extract(entry) { chunk in
            guard data.count + chunk.count <= limit else { return }
            data.append(chunk)
        }
        return try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] ?? [:]
    }

    // MARK: - 辅助：鉴权头 / cookie / 元数据 / 判定

    private func authHeaders(_ account: StoreAccount) -> [String: String] {
        var headers: [String: String] = [
            "Content-Type": "application/x-www-form-urlencoded",
            "X-Dsid": account.dsid,
            "iCloud-DSID": account.dsid
        ]
        if !account.cookie.isEmpty { headers["Cookie"] = account.cookie }
        let storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        if !storeFront.isEmpty { headers["X-Apple-Store-Front"] = storeFront }
        if !account.passwordToken.isEmpty { headers["X-Token"] = account.passwordToken }
        return headers
    }

    private static func purchaseExtraHeaders(guid: String, account: StoreAccount) -> [String: String] {
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let iso = ISO8601DateFormatter()
        return [
            "Accept": "*/*", "Accept-Language": "en-us",
            "Client-Cloud-DAAP-Request-Reason": "5",
            "Client-Cloud-Purchase-Daap-Version": "1.1/Configurator-2.0",
            "Client-DAAP-Version": "3.12",
            "Date": date.string(from: now),
            "X-Apple-I-Client-Time": iso.string(from: now),
            "X-Apple-I-Locale": "en_US", "X-Apple-I-TimeZone": "Local",
            "X-Apple-TZ": String(TimeZone.current.secondsFromGMT(for: now) / 60),
            "X-Guid": guid
        ]
    }

    private static func buyProductURL(account: StoreAccount) -> URL {
        // pod 可从 cookie 的 pod 值解析；无则从主域名走（Apple 会重定向到正确 pod）。
        var pod = ""
        for part in account.cookie.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            if pair.hasPrefix("pod=") {
                pod = String(pair.dropFirst(4))
                break
            }
        }
        if !pod.isEmpty, pod.allSatisfy({ $0.isASCII && $0.isNumber }),
           let url = URL(string: "https://p\(pod)-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct") {
            return url
        }
        return URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/buyProduct")!
    }

    private static func absorbCookies(from response: HTTPURLResponse, into account: StoreAccount) -> StoreAccount {
        guard let url = response.url else { return account }
        var fields: [String: String] = [:]
        for (key, value) in response.allHeaderFields { fields[String(describing: key)] = String(describing: value) }
        let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !received.isEmpty else { return account }
        var updated = account
        updated.cookie = mergedCookie(account.cookie, with: received)
        return updated
    }

    private static func mergedCookie(_ existing: String, with received: [HTTPCookie], now: Date = Date()) -> String {
        var names: [String] = []
        var values: [String: String] = [:]
        for part in existing.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces)
            guard let equals = pair.firstIndex(of: "="), equals != pair.startIndex else { continue }
            let name = String(pair[..<equals])
            if values[name] == nil { names.append(name) }
            values[name] = String(pair[pair.index(after: equals)...])
        }
        for cookie in received {
            if cookie.value.isEmpty || (cookie.expiresDate.map { $0 <= now } ?? false) {
                values[cookie.name] = nil
                names.removeAll { $0 == cookie.name }
            } else {
                if values[cookie.name] == nil { names.append(cookie.name) }
                values[cookie.name] = cookie.value
            }
        }
        return names.compactMap { name in values[name].map { "\(name)=\($0)" } }.joined(separator: "; ")
    }

    private static func parseSinfs(_ records: [[String: Any]]) throws -> [Data] {
        guard !records.isEmpty else {
            throw DownloadError.message("此账号没有该应用的下载授权")
        }
        var result: [Data] = []
        for record in records {
            var data: Data?
            if let raw = record["sinf"] as? Data, !raw.isEmpty { data = raw }
            else if let encoded = record["sinf"] as? String,
                    let decoded = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !decoded.isEmpty {
                data = decoded
            }
            guard let data else {
                throw DownloadError.message("应用的多组件下载授权不完整，请重新下载")
            }
            result.append(data)
        }
        return result
    }

    private static func purchaseMetadata(_ source: [String: Any], account: StoreAccount,
                                         appID: String, purchaseDate: Date) -> [String: Any] {
        var metadata = source
        let parts = account.name == account.id ? [] : account.name.split(separator: " ", maxSplits: 1).map(String.init)
        let dsidNum = UInt64(account.dsid).map(NSNumber.init(value:)) ?? NSNumber(value: 0)
        var info: [String: Any] = [
            "AppleID": account.id, "UserName": account.id,
            "DSPersonID": dsidNum, "DownloaderID": dsidNum, "PurchaserID": dsidNum,
            "FamilyID": NSNumber(value: 0)
        ]
        if let first = parts.first { info["FirstName"] = first }
        if parts.count > 1 { info["LastName"] = parts[1] }
        let storeFront = account.fullStoreFront.isEmpty ? account.storeFront : account.fullStoreFront
        if !storeFront.isEmpty { info["AccountStoreFront"] = storeFront }
        metadata["com.apple.iTunesStore.downloadInfo"] = [
            "accountInfo": info,
            "purchaseDate": ISO8601DateFormatter().string(from: purchaseDate)
        ]
        metadata["appleId"] = account.id
        metadata["apple-id"] = account.id
        metadata["userName"] = account.id
        if dsidNum.uint64Value > 0 {
            metadata["DSPersonID"] = dsidNum
            metadata["downloader-id"] = dsidNum
            metadata["purchaser-id"] = dsidNum
        }
        if let current = metadata["itemId"] {
            if let str = current as? String, let num = UInt64(str) { metadata["itemId"] = NSNumber(value: num) }
        } else if let idNum = UInt64(appID) {
            metadata["itemId"] = NSNumber(value: idNum)
        }
        if metadata["purchaseDate"] == nil { metadata["purchaseDate"] = purchaseDate }
        return metadata
    }

    private static func requiresReauthentication(_ response: [String: Any]) -> Bool {
        plistString(response["failureType"]) == "2002" ||
        plistString(response["customerMessage"]).trimmingCharacters(in: .whitespacesAndNewlines) == "Your password has changed."
    }

    private static func isSessionExpired(_ failure: String) -> Bool {
        ["1008", "2034", "2042"].contains(failure)
    }

    private static func isStoreSetupRequired(_ response: [String: Any]) -> Bool {
        let code = plistString(response["failureType"])
        return ["3038", "5111", "2022", "3002", "5062", "5304"].contains(code)
    }

    private static let maxPostPurchaseRetries = 3
    private static func postPurchaseDelay(retriesRemaining: Int) -> UInt64 {
        let attempt = max(0, maxPostPurchaseRetries - retriesRemaining)
        let seconds: [Double] = [0.8, 1.5, 2.5]
        return UInt64(seconds[min(attempt, seconds.count - 1)] * 1_000_000_000)
    }

    private static func isSafeArchivePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.contains("\\") && !path.contains("\0") && !parts.isEmpty &&
               parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func safeFileName(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>\n\r\t").union(.controlCharacters)
        let cleaned = value.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String((cleaned.isEmpty ? "App" : cleaned).prefix(80))
    }

    /// 在 zip 内替换（或新增）条目：先删旧条目，再从临时目录按路径添加。
    private static func replace(_ path: String, data: Data, archive: Archive, in workDir: URL) throws {
        guard isSafeArchivePath(path) else { throw DownloadError.message("安装包内的路径无效") }
        if let entry = archive[path] { try archive.remove(entry) }
        let scratch = workDir.appendingPathComponent("entry-\(UUID().uuidString)", isDirectory: true)
        let file = scratch.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try data.write(to: file, options: .atomic)
        try archive.addEntry(with: path, relativeTo: scratch, compressionMethod: .deflate)
    }

    /// 会话过期时用保存的密码静默重登换令牌（对齐 ipadn 的 refresh）。
    /// 用 replace 而非 upsert，避免把正在检测的其它账号切为激活态。
    private func refreshSession(_ account: StoreAccount) async throws -> StoreAccount {
        try Task.checkCancellation()
        guard !account.password.isEmpty else { throw DownloadError.verificationRequired }
        do {
            let fresh = try await StoreAuthEngine.shared.signIn(
                email: account.id, password: account.password, onStage: { _ in }
            )
            try? StoreAccountStore.shared.replace(fresh)
            return fresh
        } catch is CancellationError {
            throw CancellationError()
        } catch StoreAuthEngine.AuthError.twoFactorRequired {
            throw DownloadError.verificationRequired
        } catch {
            throw DownloadError.reauthenticationRequired
        }
    }

    private func signer() -> SLSAPSigner { SLSAPSigner.shared }

    private func persist(_ account: StoreAccount) {
        try? StoreAccountStore.shared.upsert(account)
    }

    /// 找同 appID 的已下载旧包作为增量更新的 base。只读 sidecar 小 JSON，不解压 IPA。
    /// 取最新一份，且跳过正在下载的版本（versionID 相同则内容一样，增量无意义）。
    private nonisolated static func incrementalBase(appID: String, versionID: String?) -> URL? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: AppPaths.storeIPAs,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return nil }
        let decoder = JSONDecoder()
        var best: (url: URL, date: Date)?
        for url in urls where url.pathExtension.lowercased() == "ipa" {
            guard let data = try? Data(contentsOf: StoreDownloadLibrary.metadataURL(for: url)),
                  let meta = try? decoder.decode(StoreIPAMetadata.self, from: data),
                  meta.appID == appID else { continue }
            if let versionID, !meta.versionID.isEmpty, meta.versionID == versionID { continue }
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if best == nil || date > best!.date { best = (url, date) }
        }
        return best?.url
    }

    /// 下载成功时给 UI 一个停在 100% 的收尾进度，随后由 finalize 阶段接管文案。
    private func progressDone(_ onProgress: ProgressHandler?, expected: Int64) {
        onProgress?(SLIPADownloadProgress(fraction: 1, received: expected,
                                          expected: expected, bytesPerSecond: 0, finished: true))
    }
}
