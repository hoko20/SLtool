import Foundation

/// 微信语音（.aud / .amr）转 WAV 的共享服务。
///
/// 底层是内置的 SILK v3 解码器（SLVoiceDecode.m），把微信语音真正解码成
/// 16-bit PCM WAV，之后 AVAudioPlayer / AVPlayer 都能直接播放。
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
        init(wavURL: URL) { self.wavURL = wavURL }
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

    /// 把语音文件转成可播放的 WAV。结果落磁盘缓存，重复调用直接复用。
    /// 返回 nil 表示无法转换（格式不支持或解码失败），并给出原因。
    static func convert(_ url: URL) async -> Result<ConvertResult, VoiceError> {
        let cacheURL = cacheDir.appendingPathComponent(cacheKey(for: url))
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            return .success(ConvertResult(wavURL: cacheURL))
        }

        let source = url
        let cacheTarget = cacheURL
        return await Task.detached(priority: .userInitiated) { () -> Result<ConvertResult, VoiceError> in
            guard let data = try? Data(contentsOf: source) else {
                return .failure(VoiceError("无法读取这个语音文件"))
            }
            let fmt = Self.detectFormat(data)
            if fmt == .amr {
                return .failure(VoiceError("这是 AMR 编码的语音，iOS 无法直接解码。请在源 App 里导出为 WAV，或转发 SILK 格式（.aud）后再试。"))
            }
            if fmt == .unknown {
                return .failure(VoiceError("无法识别的语音格式（既不是 SILK v3 也不是 AMR）"))
            }

            var outPtr: UnsafeMutablePointer<UInt8>?
            var outLen: Int = 0
            let code = data.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return SLVoiceDecodeToWAV(
                    base.assumingMemoryBound(to: UInt8.self),
                    raw.count,
                    &outPtr,
                    &outLen
                )
            }
            guard code == 0, let out = outPtr, outLen > 0 else {
                if let p = outPtr { SLVoiceFreeWAV(p) }
                return .failure(VoiceError("语音解码失败（错误码 \(code)），文件可能已损坏或不是微信语音"))
            }
            defer { SLVoiceFreeWAV(out) }

            let wav = Data(bytes: out, count: outLen)
            do {
                try wav.write(to: cacheTarget, options: .atomic)
                return .success(ConvertResult(wavURL: cacheTarget))
            } catch {
                return .failure(VoiceError("写入转换结果失败：\(error.localizedDescription)"))
            }
        }.value
    }

    /// 用文件的路径 + 大小 + 修改时间做 key，内容变了 key 也变，避免读到旧缓存。
    private static func cacheKey(for url: URL) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let raw = "\(url.path)|\(size)|\(Int64(mtime))"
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
