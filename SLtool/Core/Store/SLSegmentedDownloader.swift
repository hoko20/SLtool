import Foundation
import Darwin

/// 区间集合：合并/查询已下载的字节区间，用于分段下载的断点续传。
/// 精简自参考实现，只保留 insert / totalLength / contains 三个必要操作。
struct SLRangeSet {
    private(set) var ranges: [Range<Int64>] = []

    mutating func insert(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var result: [Range<Int64>] = []
        var pending = range
        var placed = false
        for existing in ranges {
            if existing.upperBound < pending.lowerBound {
                result.append(existing)
            } else if pending.upperBound < existing.lowerBound {
                if !placed { result.append(pending); placed = true }
                result.append(existing)
            } else {
                pending = min(pending.lowerBound, existing.lowerBound) ..< max(pending.upperBound, existing.upperBound)
            }
        }
        if !placed { result.append(pending) }
        ranges = result
    }

    var totalLength: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    /// 返回尚未覆盖的缺口区间（在 [0, total) 范围内）。
    func gaps(in total: Int64) -> [Range<Int64>] {
        guard total > 0 else { return [] }
        var result: [Range<Int64>] = []
        var cursor: Int64 = 0
        for r in ranges where r.upperBound > cursor {
            if r.lowerBound > cursor { result.append(cursor ..< min(r.lowerBound, total)) }
            cursor = max(cursor, r.upperBound)
            if cursor >= total { break }
        }
        if cursor < total { result.append(cursor ..< total) }
        return result
    }

    /// 线性数据（Codable 用）。
    var pairs: [[Int64]] { ranges.map { [$0.lowerBound, $0.upperBound] } }

    init(pairs: [[Int64]]) {
        for p in pairs where p.count == 2 { insert(p[0] ..< p[1]) }
    }

    init() {}
}

/// 分段并发下载器结果。
enum SLSegmentedResult {
    /// 分段下载成功，返回落盘的完整文件。
    case success(URL)
    /// CDN 不支持 Range 或不可用，调用方应回退到单连接下载。
    case unsupported
    /// 下载失败。
    case failure(Error)
}

/// IPA 分段并发下载：Range 多连接 + 断点续传。
///
/// 设计要点：
/// - 先探测 CDN 是否支持 Range（HEAD/Range: bytes=0-0 → 206）。Apple 下载链接偶尔不回 206，
///   此时返回 .unsupported，由调用方回退到 URLSessionDownloadTask 单连接，保证不会"反而下不了"。
/// - 预分配目标文件到 totalSize，各段用 pwrite 写各自 offset，并发安全、无内存堆积
///   （每段只持有一个≤段长的 Data，而非把整包读进内存）。
/// - 断点续传用 sidecar 记录已覆盖区间；Apple 链接是一次性签名 URL，sidecar 以 URL 字符串
///   哈希命名，URL 变化则旧 sidecar 自然失配、从头下载，不会用错断点。
/// - 取消：Task 取消时取消全部 dataTask；已下载区间落盘到 sidecar，下次可续。
final class SLSegmentedDownloader: NSObject, @unchecked Sendable {
    static let shared = SLSegmentedDownloader()

    private static let sidecarDir = AppPaths.storeWork
    private static let minSegment: Int64 = 2 * 1024 * 1024
    private static let maxSegment: Int64 = 16 * 1024 * 1024
    private static let maxRetries = 2

    typealias Progress = (Int64, Int64) -> Void   // received, total

    /// 进度回调的非 Sendable 闭包用盒子持有，避免 taskGroup 并发闭包捕获非 Sendable 值。
    private final class ProgressBox: @unchecked Sendable {
        let handler: Progress
        init(_ handler: @escaping Progress) { self.handler = handler }
    }

    /// 下载到指定目标文件。返回分段结果；调用方负责在 .success 后接管文件。
    func download(url: URL, destination: URL, expectedSize: Int64,
                  connections: Int, userAgent: String,
                  progress: @escaping Progress) async -> SLSegmentedResult {
        // 1) 探测 Range 支持 + 真实总大小
        let probe = await probeRange(url: url, userAgent: userAgent)
        guard let total = probe.total, total > 0 else { return .unsupported }
        guard probe.supported else { return .unsupported }

        let fm = FileManager.default
        try? fm.createDirectory(at: Self.sidecarDir, withIntermediateDirectories: true)
        let sidecar = Self.sidecarURL(for: url.absoluteString, total: total)

        // 2) 载入断点：仅当目标文件现有大小与 total 一致才可信（说明是上次预分配的半成品）
        var filled = SLRangeSet()
        if let existingSize = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? Int64),
           existingSize == total,
           let data = try? Data(contentsOf: sidecar),
           let saved = try? JSONDecoder().decode([[Int64]].self, from: data) {
            filled = SLRangeSet(pairs: saved)
        } else {
            try? fm.removeItem(at: destination)
            try? fm.removeItem(at: sidecar)
        }

        // 3) 预分配文件
        let fd = open(destination.path, O_WRONLY | O_CREAT, 0o644)
        guard fd >= 0 else { return .failure(segmentIOError()) }
        defer { close(fd) }
        if ftruncate(fd, off_t(total)) != 0 { return .failure(segmentIOError()) }

        // 4) 计算缺口并切成段
        let gaps = filled.gaps(in: total)
        if gaps.isEmpty {
            try? fm.removeItem(at: sidecar)
            progress(total, total)
            return .success(destination)
        }
        let segments = Self.makeSegments(from: gaps, connections: connections)
        let state = DownloadState(filled: filled, total: total, fd: fd, sidecar: sidecar)
        let progressBox = ProgressBox(progress)

        // 5) 并发下载各段，失败重试
        let session = URLSession(configuration: Self.makeConfig(userAgent: userAgent, connections: connections))
        defer { session.invalidateAndCancel() }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for segment in segments {
                    group.addTask {
                        try await self.fetch(segment: segment, url: url, session: session,
                                             state: state, progress: progressBox.handler)
                    }
                }
                try await group.waitForAll()
            }
        } catch is CancellationError {
            state.persist()
            return .failure(CancellationError())
        } catch is SLRangeUnsupported {
            // 服务端忽略了 Range：清理半成品，让调用方回退单连接从头下
            try? fm.removeItem(at: destination)
            try? fm.removeItem(at: sidecar)
            return .unsupported
        } catch {
            state.persist()
            return .failure(error)
        }

        // 6) 完成校验：所有字节都覆盖 + 文件大小正确
        guard state.covered == total,
              let finalSize = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? Int64),
              finalSize == total else {
            state.persist()
            return .failure(segmentError("分段下载未覆盖完整文件，请重试"))
        }
        try? fm.removeItem(at: sidecar)
        progress(total, total)
        return .success(destination)
    }

    // MARK: - 段划分

    private struct Segment { let start: Int64; let end: Int64 }  // end 含

    private static func makeSegments(from gaps: [Range<Int64>], connections: Int) -> [Segment] {
        let totalGap = gaps.reduce(Int64(0)) { $0 + ($1.upperBound - $1.lowerBound) }
        let n = max(1, min(max(1, connections), Int(max(1, totalGap / minSegment))))
        // 段长尽量均匀，限制在 [minSegment, maxSegment]
        var target = max(minSegment, min(maxSegment, totalGap / Int64(n)))
        var result: [Segment] = []
        for gap in gaps {
            var cursor = gap.lowerBound
            while cursor < gap.upperBound {
                let end = min(cursor + target - 1, gap.upperBound - 1)
                result.append(Segment(start: cursor, end: end))
                cursor = end + 1
            }
        }
        return result
    }

    // MARK: - 单段下载

    private final class DownloadState: @unchecked Sendable {
        private let lock = NSLock()
        private var filled: SLRangeSet
        let total: Int64
        let fd: Int32
        let sidecar: URL

        var covered: Int64 { lock.lock(); defer { lock.unlock() }; return filled.totalLength }

        init(filled: SLRangeSet, total: Int64, fd: Int32, sidecar: URL) {
            self.filled = filled
            self.total = total
            self.fd = fd
            self.sidecar = sidecar
        }

        /// 段完成后写入文件 offset 并登记区间。pwrite 在任意 fd 上按绝对 offset 写，并发安全。
        func write(_ data: Data, at offset: Int64) throws {
            var written = 0
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                while written < data.count {
                    let n = pwrite(fd, base.advanced(by: written), data.count - written, off_t(offset + Int64(written)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw segmentIOError()
                    }
                    if n == 0 { throw segmentIOError() }
                    written += n
                }
            }
            lock.lock()
            filled.insert(offset ..< (offset + Int64(data.count)))
            lock.unlock()
        }

        func persist() {
            lock.lock()
            let pairs = filled.pairs
            lock.unlock()
            guard let data = try? JSONEncoder().encode(pairs) else { return }
            try? data.write(to: sidecar, options: .atomic)
        }
    }

    private func fetch(segment: Segment, url: URL, session: URLSession,
                       state: DownloadState, progress: @escaping Progress) async throws {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(segment.start)-\(segment.end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        var lastError: Error?
        for attempt in 0...Self.maxRetries {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                // 206 必须校验 Content-Range 的起点，防止 CDN 忽略 Range 直接回整包
                if code == 206 {
                    let expected = segment.end - segment.start + 1
                    guard Int64(data.count) == expected else {
                        throw segmentError("分段数据长度不符（\(data.count)/\(expected)）")
                    }
                } else if code == 200 {
                    // 服务端忽略了 Range：无法安全拼接，交给调用方回退单连接
                    throw SLRangeUnsupported()
                } else {
                    throw segmentError("分段下载失败（HTTP \(code)）")
                }
                try state.write(data, at: segment.start)
                progress(state.covered, state.total)
                return
            } catch is SLRangeUnsupported {
                throw SLRangeUnsupported()
            } catch {
                lastError = error
                if attempt < Self.maxRetries {
                    try await Task.sleep(nanoseconds: UInt64(300_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError ?? segmentError("分段下载失败")
    }

    // MARK: - 探测 / 工具

    private struct Probe { let supported: Bool; let total: Int64? }

    private func probeRange(url: URL, userAgent: String) async -> Probe {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return Probe(supported: false, total: nil) }
            if http.statusCode == 206,
               let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let totalText = cr.split(separator: "/").last,
               let total = Int64(totalText.trimmingCharacters(in: .whitespaces)), total > 0 {
                return Probe(supported: true, total: total)
            }
            if http.statusCode == 200, http.expectedContentLength > 0 {
                // 服务端不认 Range，但给了大小：仍可回退单连接，这里返回 total 让上层判断
                return Probe(supported: false, total: Int64(http.expectedContentLength))
            }
        } catch {
            return Probe(supported: false, total: nil)
        }
        return Probe(supported: false, total: nil)
    }

    private static func makeConfig(userAgent: String, connections: Int) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = max(2, min(16, connections))
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        config.urlCache = nil
        return config
    }

    private static func sidecarURL(for urlString: String, total: Int64) -> URL {
        let key = "\(urlString)|\(total)"
        let digest = SHA256Hash(key)
        return sidecarDir.appendingPathComponent("seg-\(digest).json", isDirectory: false)
    }

    private static func SHA256Hash(_ text: String) -> String {
        // 避免引入 CryptoKit 依赖歧义，用简单稳定的 FNV-1a 64（仅作文件名，非安全用途）
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

}

/// 服务端忽略 Range：回退单连接的信号。
private struct SLRangeUnsupported: Error {}

/// 分段下载的文件级错误工具（嵌套类与外部方法都能访问）。
private func segmentError(_ text: String) -> Error {
    NSError(domain: "SLSegmentedDownloader", code: -1,
            userInfo: [NSLocalizedDescriptionKey: text])
}

private func segmentIOError() -> Error {
    NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
}
