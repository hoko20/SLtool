import Foundation

/// 微信语音（.aud / .amr）转 WAV 的共享服务。
///
/// 底层是内置的 SILK v3 解码器（SLVoiceDecode.m）。支持：
/// - "#!SILK_V3"
/// - 微信 0x02/0x03 + "#!SILK_V3"（0x02 = 16 kHz）
/// - 裸 SILK 码流（16 kHz / 24 kHz 回退）
/// 转换在后台线程进行，结果缓存到临时目录，避免重复解码和内存堆积。
enum SLVoiceConverter {

    /// 探测到的语音格式。
    enum Format: Int {
        case unknown = 0
        case silk = 1
        /// 真 AMR-NB：内置解码器不支持，给出明确提示。
        case amr = 2
    }

    final class ConvertResult {
        let wavURL: URL
        let sampleRate: Int
        init(wavURL: URL, sampleRate: Int) {
            self.wavURL = wavURL
            self.sampleRate = sampleRate
        }
    }

    /// Result 的 Failure 必须是 Error；用本地化描述承载提示文案。
    struct VoiceError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    private static let cacheDir: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SLVoiceCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 语音解码缓存目录，供缓存清理页展示与清理。
    static var cacheDirectory: URL { cacheDir }

    /// 语音文件扩展名集合（大小写不敏感）。
    static let voiceExtensions: Set<String> = ["aud", "amr", "slk", "silk"]

    static func isVoiceFile(_ url: URL) -> Bool {
        voiceExtensions.contains(url.pathExtension.lowercased())
    }

    /// 探测格式。
    static func detectFormat(_ url: URL) -> Format {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return .unknown }
        return detectFormat(data)
    }

    static func detectFormat(_ data: Data) -> Format {
        let code = data.withUnsafeBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return 0 }
            return SLVoiceDetectFormat(base.assumingMemoryBound(to: UInt8.self), raw.count)
        }
        return Format(rawValue: Int(code)) ?? .unknown
    }

    private static func detectedSampleRate(_ data: Data) -> Int {
        data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 24000 }
            let rate = Int(SLVoiceDetectedSampleRate(base.assumingMemoryBound(to: UInt8.self), raw.count))
            return rate == 0 ? 24000 : rate
        }
    }

    private static func hexPreview(_ data: Data) -> String {
        let bytes = Array(data.prefix(12))
        guard !bytes.isEmpty else { return "空文件" }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    /// 把语音文件转成可播放的 WAV。结果落磁盘缓存，重复调用直接复用。
    static func convert(_ url: URL) async -> Result<ConvertResult, VoiceError> {
        let cacheURL = cacheDir.appendingPathComponent(cacheKey(for: url))
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            let rate = wavSampleRate(cacheURL) ?? 24000
            return .success(ConvertResult(wavURL: cacheURL, sampleRate: rate))
        }

        let source = url
        let cacheTarget = cacheURL
        return await Task.detached(priority: .userInitiated) { () -> Result<ConvertResult, VoiceError> in
            guard let data = try? Data(contentsOf: source) else {
                return .failure(VoiceError("无法读取这个语音文件"))
            }
            let fmt = Self.detectFormat(data)
            if fmt == .amr {
                return .failure(VoiceError("这是真 AMR-NB 编码，iOS 无法直接解码。微信语音常把 SILK 数据命名为 .amr，若仍无法播放请从源 App 导出 WAV 后再试。"))
            }
            if fmt == .unknown {
                return .failure(VoiceError("无法识别这段语音（前 12 字节：\(Self.hexPreview(data))）。它既不是标准 SILK v3，也不是 AMR。"))
            }

            let rate = Self.detectedSampleRate(data)
            let offset = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Int(SLVoicePayloadOffset(base.assumingMemoryBound(to: UInt8.self), raw.count))
            }

            var outPtr: UnsafeMutablePointer<UInt8>?
            var outLen: Int = 0
            let code = data.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return SLVoiceDecodeToWAVWithRate(
                    base.assumingMemoryBound(to: UInt8.self),
                    raw.count,
                    offset,
                    Int32(rate),
                    &outPtr,
                    &outLen
                )
            }
            // 头里的采样率只作为首选；失败时让 C 层再按 16 kHz / 24 kHz 回退一次。
            var finalCode = code
            if code != 0 || outPtr == nil {
                if let p = outPtr { SLVoiceFreeData(p) }
                outPtr = nil
                outLen = 0
                finalCode = data.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.baseAddress else { return -1 }
                    return SLVoiceDecodeToWAV(
                        base.assumingMemoryBound(to: UInt8.self),
                        raw.count,
                        &outPtr,
                        &outLen
                    )
                }
            }
            guard finalCode == 0, let out = outPtr, outLen > 0 else {
                if let p = outPtr { SLVoiceFreeData(p) }
                return .failure(VoiceError("语音解码失败（错误码 \(finalCode)，前 12 字节：\(Self.hexPreview(data))），文件可能已损坏或不是微信语音。"))
            }
            defer { SLVoiceFreeData(out) }

            let wav = Data(bytes: out, count: outLen)
            let usedRate = Self.wavSampleRate(wav) ?? rate
            do {
                try wav.write(to: cacheTarget, options: .atomic)
                return .success(ConvertResult(wavURL: cacheTarget, sampleRate: usedRate))
            } catch {
                return .failure(VoiceError("写入转换结果失败：\(error.localizedDescription)"))
            }
        }.value
    }

    /// 从 44 字节标准 WAV 头读取采样率。
    private static func wavSampleRate(_ url: URL) -> Int? {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) else { return nil }
        return wavSampleRate(data)
    }

    private static func wavSampleRate(_ data: Data) -> Int? {
        guard data.count >= 28 else { return nil }
        let magic = Data(data.prefix(4))
        guard magic == Data("RIFF".utf8) else { return nil }
        return data.withUnsafeBytes { raw -> Int in
            let bytes = raw.bindMemory(to: UInt8.self)
            return Int(bytes[24]) | (Int(bytes[25]) << 8) | (Int(bytes[26]) << 16) | (Int(bytes[27]) << 24)
        }
    }

    /// 用路径 + 大小 + 修改时间 + 解码版本做 key，内容变了 key 也变。
    private static func cacheKey(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let raw = "v2|\(url.path)|\(size)|\(Int64(mtime))"
        var hash = UInt64(14695981039346656037)
        for byte in raw.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx.wav", hash)
    }

    /// 清理所有转换缓存，避免长期占用磁盘。
    static func clearCache() {
        try? FileManager.default.removeItem(at: cacheDir)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }
}
