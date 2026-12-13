import Foundation
import Compression

/// 签名注入工具自用的最小归档解析器：从 deb（ar + data.tar.gz）里取出内部文件。
/// zip 由 ZIPFoundation 处理，这里只补 deb。全程在内存/临时目录，不碰 SLtool 其它目录。
enum SIArchive {

    // MARK: - deb (ar archive)

    static func extractDeb(_ url: URL, to dir: URL) throws {
        let data = try Data(contentsOf: url)
        var bytes = [UInt8](data)
        guard bytes.count >= 8,
              String(decoding: bytes[0..<8], as: UTF8.self) == "!<arch>\n" else {
            throw SIError.message("不是有效的 .deb（ar 头不匹配）")
        }

        // ar 成员：60 字节头 + 数据（奇数长度补一个 \n）
        var offset = 8
        var payloads: [(name: String, data: Data)] = []
        while offset + 60 <= bytes.count {
            let hdr = Array(bytes[offset..<(offset + 60)])
            let name = ascii(hdr, 0..<16)
            let size = Int(ascii(hdr, 48..<58)) ?? 0
            offset += 60
            guard size >= 0, offset + size <= bytes.count else { break }
            payloads.append((name, Data(bytes[offset..<(offset + size)])))
            offset += size + (size % 2)
        }

        // 优先 data.tar.gz；xz/zst 系统 Compression 不支持，明确报错而不是静默失败
        if let gz = payloads.first(where: { $0.name.hasPrefix("data.tar") && ($0.name.hasSuffix(".gz") || $0.name.hasSuffix(".gzip")) }) {
            guard let tar = gunzip(gz.data) else {
                throw SIError.message("deb 里的 data.tar.gz 解压失败")
            }
            try extractTar(Data(tar), to: dir)
            return
        }
        if payloads.contains(where: { $0.name.hasPrefix("data.tar") }) {
            throw SIError.message("deb 用了 xz/zst 压缩，当前不支持；请用 gzip 版或改用 zip 打包 dylib")
        }
        throw SIError.message("deb 里没有 data.tar 数据段")
    }

    // MARK: - tar

    private static func extractTar(_ data: Data, to dir: URL) throws {
        let bytes = [UInt8](data)
        var offset = 0
        let fm = FileManager.default
        while offset + 512 <= bytes.count {
            let header = Array(bytes[offset..<(offset + 512)])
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
            guard offset + size <= bytes.count else { break }
            let fileData = Data(bytes[offset..<(offset + size)])
            offset += ((size + 511) / 512) * 512

            // 防目录穿越
            let clean = (relative as NSString).lastPathComponent
            guard clean.lowercased().hasSuffix(".dylib") else { continue }
            let dest = dir.appendingPathComponent(clean)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fileData.write(to: dest, options: .atomic)
        }
    }

    // MARK: - gzip (Compression framework, zlib 解码自动识别 gzip 头)

    private static func gunzip(_ data: Data) -> Data? {
        let block = 64 * 1024
        var output = Data()
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: block)
        defer { dst.deallocate() }

        return data.withUnsafeBytes { raw -> Data? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var stream = compression_stream(
                dst_ptr: dst, dst_size: block,
                src_ptr: UnsafeMutablePointer(mutating: base), src_size: data.count,
                state: nil, status: COMPRESSION_STATUS_OK, flags: 0
            )
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ALGORITHM_ZLIB) != COMPRESSION_STATUS_ERROR else {
                return nil
            }
            defer { compression_stream_destroy(&stream) }

            while true {
                let status = compression_stream_process(&stream, 0)
                let produced = block - stream.dst_size
                if produced > 0 { output.append(dst, count: produced) }
                if status == COMPRESSION_STATUS_END { return output }
                if status == COMPRESSION_STATUS_ERROR { return nil }
                if stream.src_size == 0 && produced == 0 { return nil }
                stream.dst_ptr = dst
                stream.dst_size = block
            }
        }
    }

    // MARK: - helper

    private static func ascii(_ bytes: [UInt8], _ range: Range<Int>) -> String {
        guard range.upperBound <= bytes.count else { return "" }
        let slice = bytes[range]
        var text = String(decoding: slice, as: UTF8.self)
        text = text.replacingOccurrences(of: "\0", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
