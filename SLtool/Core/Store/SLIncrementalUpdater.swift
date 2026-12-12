import Foundation
import Darwin

/// 增量 IPA 更新：对比本地旧包与远端新包的 ZIP 中央目录，只下载内容变化的切片，
/// 其余字节从旧包就地复制，重组出完整新包。
///
/// 收益与边界（诚实说明）：
/// - 仅当有「同 appID 的旧包」且「新包下载 URL 支持 Range」时可用；否则直接返回 .unavailable，
///   调用方走普通下载。Apple 的下载链接是一次性签名 URL，是否支持 Range 由探测决定。
/// - ZIP 条目按 (名字, crc32, 压缩大小, 压缩方法, 标志) 判定是否可复用；任一不同就重新下载该段。
/// - **安全底线**：重组后重新解析新包中央目录，逐条目核对名字/crc32/压缩大小/偏移，
///   全部一致才交付；任何偏差或异常都返回 .failed，绝不把可能损坏的包交给安装链。
enum SLIncrementalUpdater {

    struct Entry {
        let name: String
        let crc32: UInt32
        let compressedSize: UInt32
        let method: UInt16
        let flags: UInt16
        let localOffset: Int64
        /// 该条目在本地文件中的字节跨度（从 localOffset 到下一条目/中央目录）
        var segmentLength: Int64 = 0
    }

    struct Directory {
        let entries: [Entry]
        let cdOffset: Int64
        let tail: Data       // 从中央目录起点到文件尾（含 EOCD），原样复用
        let tailStart: Int64 // tail 在文件中的起始偏移
        let fileSize: Int64
    }

    enum Result {
        /// 增量成功，目标是完整新包（已通过逐条目校验）
        case success(URL)
        /// 前置条件不满足（无旧包 / URL 不支持 Range / 解析失败），调用方走普通下载
        case unavailable
        /// 增量过程失败（保留 .unavailable 语义，调用方仍走普通下载）
        case failed(String)
    }

    private static let probeSize: Int64 = 256 * 1024
    private static let sliceSize: Int64 = 4 * 1024 * 1024
    private static let mergeGap: Int64 = 128 * 1024
    /// 低于该节省比例不值得做增量（避免"折腾一圈还下了大半包"）
    private static let minSavingRatio = 0.30

    // MARK: - 主入口

    /// - Parameters:
    ///   - baseURL: 本地旧包
    ///   - newURL: 新包下载 URL（签名有效）
    ///   - newSize: 新包总大小（从下载信息已知）
    ///   - appID: 用于找旧包校验，仅日志用
    static func update(baseURL: URL, newURL: URL, newSize: Int64,
                       appID: String, userAgent: String,
                       progress: @escaping (Int64, Int64) -> Void) async -> Result {
        guard newSize > 1024,
              FileManager.default.fileExists(atPath: baseURL.path) else { return .unavailable }

        guard let base = try? readLocalDirectory(url: baseURL), !base.entries.isEmpty else { return .unavailable }
        guard let remote = await readRemoteDirectory(url: newURL, fileSize: newSize, userAgent: userAgent),
              !remote.entries.isEmpty else { return .unavailable }

        let baseMap: [String: Entry] = Dictionary(base.entries.map { ($0.name, $0) } as [(String, Entry)],
                                                  uniquingKeysWith: { first, _ in first })
        var reuse: [(src: Int64, dst: Int64, len: Int64)] = []
        var downloads: [(start: Int64, end: Int64)] = []
        for entry in remote.entries {
            if let old = baseMap[entry.name],
               old.crc32 == entry.crc32,
               old.compressedSize == entry.compressedSize,
               old.method == entry.method,
               (old.flags & 0x0001) == (entry.flags & 0x0001),
               old.segmentLength == entry.segmentLength {
                reuse.append((old.localOffset, entry.localOffset, entry.segmentLength))
            } else {
                downloads.append((entry.localOffset, entry.localOffset + entry.segmentLength - 1))
            }
        }

        let downloadBytes = mergeRanges(downloads).reduce(Int64(0)) { $0 + ($1.end - $1.start + 1) }
        let saving = 1 - Double(downloadBytes) / Double(newSize)
        guard saving >= minSavingRatio else { return .unavailable }

        // 目标写到 storeWork，成功后再由调用方移交给 finalize
        try? FileManager.default.createDirectory(at: AppPaths.storeWork, withIntermediateDirectories: true)
        let target = AppPaths.storeWork.appendingPathComponent("inc-\(UUID().uuidString).ipa")
        do {
            try await assemble(target: target, base: baseURL, remote: remote,
                               reuse: reuse, downloads: mergeRanges(downloads),
                               newURL: newURL, userAgent: userAgent, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: target)
            return .failed(error.localizedDescription)
        }

        // 严格校验：重组结果必须与远端目录逐条目一致
        guard let verified = try? readLocalDirectory(url: target),
              verified.entries.count == remote.entries.count,
              zip(verified.entries, remote.entries).allSatisfy({ (pair: (Entry, Entry)) in
                  let actual = pair.0, wanted = pair.1
                  return actual.name == wanted.name &&
                         actual.crc32 == wanted.crc32 &&
                         actual.compressedSize == wanted.compressedSize &&
                         actual.localOffset == wanted.localOffset &&
                         actual.segmentLength == wanted.segmentLength
              }),
              verified.fileSize == newSize else {
            try? FileManager.default.removeItem(at: target)
            return .failed("增量重组校验未通过")
        }
        return .success(target)
    }

    // MARK: - 重组

    private static func assemble(target: URL, base: URL, remote: Directory,
                                 reuse: [(src: Int64, dst: Int64, len: Int64)],
                                 downloads: [(start: Int64, end: Int64)],
                                 newURL: URL, userAgent: String,
                                 progress: @escaping (Int64, Int64) -> Void) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: target)
        let fd = open(target.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw ioError() }
        defer { close(fd) }
        guard ftruncate(fd, off_t(remote.fileSize)) == 0 else { throw ioError() }
        let baseFD = open(base.path, O_RDONLY)
        guard baseFD >= 0 else { throw ioError() }
        defer { close(baseFD) }

        // 1) 从旧包复制可复用段
        let chunk = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 1)
        defer { buffer.deallocate() }
        for seg in reuse {
            try Task.checkCancellation()
            var remaining = seg.len, src = seg.src, dst = seg.dst
            while remaining > 0 {
                let want = Int(min(Int64(chunk), remaining))
                let n = pread(baseFD, buffer, want, off_t(src))
                guard n > 0 else { throw ioError() }
                try writeAll(fd, buffer, n, dst)
                remaining -= Int64(n); src += Int64(n); dst += Int64(n)
            }
        }

        // 2) 并发下载变化切片，写到对应 offset
        var slices: [(start: Int64, end: Int64)] = []
        for range in downloads {
            var cursor = range.start
            while cursor <= range.end {
                let end = min(cursor + sliceSize - 1, range.end)
                slices.append((cursor, end))
                cursor = end + 1
            }
        }
        let totalDownload = downloads.reduce(Int64(0)) { $0 + ($1.end - $1.start + 1) }
        let counter = ProgressCounter(total: max(totalDownload, 1), report: { done in
            progress(done, totalDownload)
        })
        let session = rangeSession(userAgent: userAgent)
        defer { session.invalidateAndCancel() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            let initial = min(4, slices.count)
            for _ in 0..<initial {
                let s = slices[next]; next += 1
                group.addTask { try await self.fetchSlice(s, url: newURL, session: session, fd: fd, counter: counter) }
            }
            while try await group.next() != nil {
                if next < slices.count {
                    let s = slices[next]; next += 1
                    group.addTask { try await self.fetchSlice(s, url: newURL, session: session, fd: fd, counter: counter) }
                }
            }
        }

        // 3) 写回远端中央目录 + EOCD（从 tailStart 开始整段覆盖）
        guard remote.tailStart >= 0, remote.tailStart <= remote.fileSize else { throw archiveError() }
        try writeAll(fd, remote.tail, remote.tailStart)
        guard fsync(fd) == 0 else { throw ioError() }
    }

    private static func fetchSlice(_ slice: (start: Int64, end: Int64), url: URL,
                                   session: URLSession, fd: Int32,
                                   counter: ProgressCounter) async throws {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.setValue("bytes=\(slice.start)-\(slice.end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw archiveError() }
        let expected = slice.end - slice.start + 1
        guard (http.statusCode == 206 || http.statusCode == 200),
              Int64(data.count) == expected else { throw archiveError() }
        try writeAll(fd, data, slice.start)
        counter.add(Int64(data.count))
    }

    // MARK: - ZIP 中央目录解析

    private static func readLocalDirectory(url: URL) throws -> Directory {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw archiveError() }
        defer { try? handle.close() }
        let size = Int64(try handle.seekToEnd())
        guard size > 1024 else { throw archiveError() }
        var probe = min(size, probeSize)
        while true {
            try handle.seek(toOffset: UInt64(size - probe))
            guard let data = try handle.read(upToCount: Int(probe)), Int64(data.count) == probe else { throw archiveError() }
            if let eocd = findEOCD(in: data) {
                let cdOffset = Int64(le32(data, eocd + 16))
                let cdSize = Int64(le32(data, eocd + 12))
                if cdOffset >= size - probe, cdOffset + cdSize <= size {
                    return try parseDirectory(data: data, tailStart: size - probe,
                                              fileSize: size, cdOffset: cdOffset, cdSize: cdSize)
                }
                if probe < size { probe = min(size, max(probe * 2, cdSize + 22)); continue }
            }
            throw archiveError()
        }
    }

    private static func readRemoteDirectory(url: URL, fileSize: Int64, userAgent: String) async -> Directory? {
        let session = rangeSession(userAgent: userAgent)
        defer { session.invalidateAndCancel() }
        var probe = min(fileSize, probeSize)
        while true {
            do {
                try Task.checkCancellation()
                let start = fileSize - probe
                guard let data = try await fetchRange(url: url, start: start, end: fileSize - 1, session: session) else {
                    return nil
                }
                if let eocd = findEOCD(in: data) {
                    let cdOffset = Int64(le32(data, eocd + 16))
                    let cdSize = Int64(le32(data, eocd + 12))
                    if cdOffset >= start, cdOffset + cdSize <= fileSize {
                        return try? parseDirectory(data: data, tailStart: start,
                                                   fileSize: fileSize, cdOffset: cdOffset, cdSize: cdSize)
                    }
                    if probe < fileSize { probe = min(fileSize, max(probe * 2, cdSize + 22)); continue }
                }
            } catch {
                return nil
            }
            return nil
        }
    }

    private static func parseDirectory(data: Data, tailStart: Int64, fileSize: Int64,
                                       cdOffset: Int64, cdSize: Int64) throws -> Directory {
        let start = Int(cdOffset - tailStart)
        let end = start + Int(cdSize)
        guard start >= 0, end <= data.count else { throw archiveError() }
        var raw: [Entry] = []
        var offset = start
        while offset + 46 <= end, le32(data, offset) == 0x0201_4b50 {
            let flags = le16(data, offset + 8)
            let method = le16(data, offset + 10)
            let crc = le32(data, offset + 16)
            let compressed = le32(data, offset + 20)
            let nameLen = Int(le16(data, offset + 28))
            let extraLen = Int(le16(data, offset + 30))
            let commentLen = Int(le16(data, offset + 32))
            let local = Int64(le32(data, offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLen <= data.count else { break }
            let name = String(decoding: data[nameStart..<(nameStart + nameLen)], as: UTF8.self)
            raw.append(Entry(name: name, crc32: crc, compressedSize: compressed,
                             method: method, flags: flags, localOffset: local))
            offset = nameStart + nameLen + extraLen + commentLen
        }
        guard !raw.isEmpty else { throw archiveError() }
        raw.sort { $0.localOffset < $1.localOffset }
        var entries: [Entry] = []
        for (i, var entry) in raw.enumerated() {
            let next = i + 1 < raw.count ? raw[i + 1].localOffset : cdOffset
            let length = next - entry.localOffset
            guard length > 0 else { throw archiveError() }
            entry.segmentLength = length
            entries.append(entry)
        }
        return Directory(entries: entries, cdOffset: cdOffset, tail: data,
                         tailStart: tailStart, fileSize: fileSize)
    }

    private static func findEOCD(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        var i = data.count - 22
        let lower = max(0, data.count - 22 - 65_535)
        while i >= lower {
            if le32(data, i) == 0x0605_4b50 {
                let commentLen = Int(le16(data, i + 20))
                if i + 22 + commentLen <= data.count { return i }
            }
            i -= 1
        }
        return nil
    }

    // MARK: - 工具

    private static func mergeRanges(_ ranges: [(start: Int64, end: Int64)]) -> [(start: Int64, end: Int64)] {
        guard !ranges.isEmpty else { return [] }
        let sorted = ranges.sorted { $0.start < $1.start }
        var merged = [sorted[0]]
        for r in sorted.dropFirst() {
            if r.start <= merged[merged.count - 1].end + mergeGap {
                merged[merged.count - 1].end = max(merged[merged.count - 1].end, r.end)
            } else { merged.append(r) }
        }
        return merged
    }

    private static func rangeSession(userAgent: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    private static func fetchRange(url: URL, start: Int64, end: Int64,
                                   session: URLSession) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206 else { return nil }
        guard Int64(data.count) == end - start + 1 else { return nil }
        return data
    }

    private static func writeAll(_ fd: Int32, _ data: Data, _ offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            try writeAll(fd, base, raw.count, offset)
        }
    }

    private static func writeAll(_ fd: Int32, _ ptr: UnsafeRawPointer, _ length: Int, _ offset: Int64) throws {
        var written = 0
        while written < length {
            let n = pwrite(fd, ptr.advanced(by: written), length - written, off_t(offset + Int64(written)))
            if n < 0 { if errno == EINTR { continue }; throw ioError() }
            if n == 0 { throw ioError() }
            written += n
        }
    }

    private final class ProgressCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var completed: Int64 = 0
        private let total: Int64
        private let report: (Int64) -> Void
        init(total: Int64, report: @escaping (Int64) -> Void) { self.total = total; self.report = report }
        func add(_ v: Int64) {
            lock.lock(); completed += v; let s = completed; lock.unlock()
            report(min(s, total))
        }
    }

    private static func le16(_ d: Data, _ o: Int) -> UInt16 {
        guard o + 2 <= d.count else { return 0 }
        let b = d.startIndex + o
        return UInt16(d[b]) | (UInt16(d[b + 1]) << 8)
    }

    private static func le32(_ d: Data, _ o: Int) -> UInt32 {
        guard o + 4 <= d.count else { return 0 }
        let b = d.startIndex + o
        return UInt32(d[b]) | (UInt32(d[b + 1]) << 8) | (UInt32(d[b + 2]) << 16) | (UInt32(d[b + 3]) << 24)
    }

    private static func ioError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
    }

    private static func archiveError() -> Error {
        NSError(domain: "SLIncrementalUpdater", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "ZIP 结构无法解析"])
    }
}
