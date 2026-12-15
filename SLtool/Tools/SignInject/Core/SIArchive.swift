import Foundation
import Compression

/// 签名注入工具自用的最小归档解析器：从 deb（ar + data.tar.gz）里取出内部文件。
/// zip 由 ZIPFoundation 处理，这里只补 deb。全程在内存/临时目录，不碰 SLtool 其它目录。
enum SIArchive {

    // MARK: - deb (ar archive)

    static func extractDeb(_ url: URL, to dir: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 8,
              String(decoding: data[0..<8], as: UTF8.self) == "!<arch>\n" else {
            throw SIError.message("不是有效的 .deb（ar 头不匹配）")
        }

        // ar 成员：60 字节头 + 数据（奇数长度补一个 \n）。
        // 在 raw buffer 上顺序扫描定位，成员数据用 Data 切片（COW 共享原缓冲，不整份拷贝）。
        var offset = 8
        var payloads: [(name: String, data: Data)] = []
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let total = raw.count
            while offset + 60 <= total {
                let hdr = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 60)])
                let name = ascii(hdr, 0..<16)
                let size = Int(ascii(hdr, 48..<58)) ?? 0
                offset += 60
                guard size >= 0, offset + size <= total else { break }
                payloads.append((name, data[offset..<(offset + size)]))
                offset += size + (size % 2)
            }
        }

        // 优先 data.tar.gz；xz/zst 系统 Compression 不支持，明确报错而不是静默失败
        if let gz = payloads.first(where: { $0.name.hasPrefix("data.tar") && ($0.name.hasSuffix(".gz") || $0.name.hasSuffix(".gzip")) }) {
            guard let tar = gunzip(gz.data) else {
                throw SIError.message("deb 里的 data.tar.gz 解压失败")
            }
            try extractTar(tar, to: dir)
            return
        }
        if payloads.contains(where: { $0.name.hasPrefix("data.tar") }) {
            throw SIError.message("deb 用了 xz/zst 压缩，当前不支持；请用 gzip 版或改用 zip 打包 dylib")
        }
        throw SIError.message("deb 里没有 data.tar 数据段")
    }

    // MARK: - tar

    private static func extractTar(_ data: Data, to dir: URL) throws {
        // 同样在 raw buffer 上扫描 tar 头，文件数据用 Data 切片，去掉整份 [UInt8] 拷贝。
        let fm = FileManager.default
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let total = raw.count
            var offset = 0
            while offset + 512 <= total {
                let header = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 512)])
                if header.allSatisfy({ $0 == 0 }) { break } // 两个全 0 块表示结束

                let nameField = ascii(header, 0..<100)
                let prefix = ascii(header, 345..<500)
                let relative = prefix.isEmpty ? nameField : "\(prefix)/\(nameField)"
                let sizeField = ascii(header, 124..<136)
                let size = Int(sizeField, radix: 8) ?? 0
                let typeFlag = header[156]

                offset += 512
                // 只落地普通文件；目录/符号链接跳过（dylib 都是普通文件）
                guard (typeFlag == 0 || typeFlag == 48), !relative.isEmpty else {
                    offset += ((size + 511) / 512) * 512
                    continue
                }
                guard offset + size <= total else { break }
                let fileData = data[offset..<(offset + size)]
                offset += ((size + 511) / 512) * 512

                // 防目录穿越
                let clean = (relative as NSString).lastPathComponent
                guard clean.lowercased().hasSuffix(".dylib") else { continue }
                let dest = dir.appendingPathComponent(clean)
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try? fileData.write(to: dest, options: .atomic)
            }
        }
    }

    // MARK: - gzip (Compression framework 的 COMPRESSION_GZIP 算法)

    private static func gunzip(_ data: Data) -> Data? {
        // data.tar.gz 是 gzip 容器；COMPRESSION_ZLIB 底层 zlib 的 inflate 会自动
        // 识别 gzip 头（iOS SDK 没有 COMPRESSION_GZIP 常量）。
        // 用一次性 decode_buffer，避免手写 stream 在输出超 64KB 时 src 指针越界。
        // 输出上限先给压缩体积的 8 倍，不够再翻倍重试，最多 4 次。
        var capacity = max(data.count * 8, 64 * 1024)
        for _ in 0..<4 {
            var output = [UInt8](repeating: 0, count: capacity)
            let written = output.withUnsafeMutableBytes { dst -> Int in
                data.withUnsafeBytes { src -> Int in
                    guard let dp = dst.baseAddress, let sp = src.baseAddress else { return 0 }
                    return compression_decode_buffer(dp, capacity, sp, data.count,
                                                     nil, COMPRESSION_ZLIB)
                }
            }
            if written > 0 && written < capacity {
                // 直接产出 Data，省掉调用方再包一层 Data(tar) 的整份拷贝。
                return Data(output[0..<written])
            }
            if written >= capacity {
                capacity *= 4
                continue
            }
            return nil
        }
        return nil
    }

    // MARK: - helper

    /// 从 raw buffer 的指定区间解出 ASCII 字段（tar/ar 头都是定长 ASCII）。
    private static func ascii(_ bytes: UnsafeRawBufferPointer, _ range: Range<Int>) -> String {
        guard range.lowerBound >= 0, range.upperBound <= bytes.count else { return "" }
        var text = String(decoding: bytes[range], as: UTF8.self)
        text = text.replacingOccurrences(of: "\0", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
