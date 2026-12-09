import Foundation
import AVFoundation
import CoreMedia

/// 常规音频（mp3 / mp4 / m4a / wav…）转 SILK 语音或 M4A 的共享服务。
///
/// SILK 路径用 AVAssetReader 解码为 16-bit 单声道 PCM，再交给内置
/// SILK 编码器；M4A 路径用 AVAssetExportSession。所有输出落磁盘缓存，
/// 不把整段音频留在 UI 状态里。
enum SLMediaConverter {

    enum OutputFormat: String, CaseIterable, Identifiable {
        case nb = "NB"
        case wb = "WB"
        case aud = "aud"
        case m4a = "M4A"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .nb: return "NB"
            case .wb: return "WB"
            case .aud: return "aud"
            case .m4a: return "M4A"
            }
        }

        var detail: String {
            switch self {
            case .nb: return "SILK v3 窄带 · 8 kHz · 15 kbps"
            case .wb: return "SILK v3 宽带 · 16 kHz · 24 kbps"
            case .aud: return "SILK v3 40 kbps · 24 kHz，微信 / QQ 的 .aud 格式"
            case .m4a: return "AAC 256 kbps 高保真，适合日常收听"
            }
        }

        var fileExtension: String {
            switch self {
            case .nb, .wb: return "silk"
            case .aud: return "aud"
            case .m4a: return "m4a"
            }
        }

        var sampleRate: Int {
            switch self {
            case .nb: return 8000
            case .wb: return 16000
            case .aud: return 24000
            case .m4a: return 0
            }
        }

        var bitRate: Int {
            switch self {
            case .nb: return 15000
            case .wb: return 24000
            case .aud: return 40000
            case .m4a: return 256000
            }
        }

        /// SILK 文件头模式：0 = 裸流，1 = "#!SILK_V3"，2/3 = 微信 0x02/0x03 前缀。
        var headerMode: Int {
            switch self {
            case .nb: return 1
            case .wb: return 2
            case .aud: return 3
            case .m4a: return 0
            }
        }
    }

    struct Converted: Identifiable {
        let id = UUID()
        let url: URL
        let sourceName: String
        let format: OutputFormat
        let durationText: String
        let sizeText: String
    }

    enum ConvertError: LocalizedError {
        case unsupportedSource
        case noAudioTrack
        case readerFailed(String)
        case tooLong
        case encodeFailed(Int)
        case exportFailed(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedSource:
                return "不支持这个文件，请选择 mp3 / mp4 / m4a / wav 等含音频的文件"
            case .noAudioTrack:
                return "这个文件里没有音频轨道"
            case .readerFailed(let message):
                return "读取音频失败：\(message)"
            case .tooLong:
                return "音频超过 10 分钟，为避免占用过多内存请先裁剪后再转换"
            case .encodeFailed(let code):
                return "SILK 编码失败（错误码 \(code)）"
            case .exportFailed(let message):
                return "M4A 导出失败：\(message)"
            case .writeFailed(let message):
                return "写入转换结果失败：\(message)"
            }
        }
    }

    private static let outputDir: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SLMediaConvertCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static let supportedExtensions: Set<String> = [
        "mp3", "mp4", "m4a", "m4b", "wav", "aac", "aiff", "aif", "caf", "flac", "ogg", "opus", "mov"
    ]

    static func isSupportedSource(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// 音频转换输出目录，供缓存清理页展示与清理。
    static var cacheDirectory: URL { outputDir }

    static func clearCache() {
        try? FileManager.default.removeItem(at: outputDir)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    }

    static func convert(source: URL, format: OutputFormat) async throws -> Converted {
        guard isSupportedSource(source) else { throw ConvertError.unsupportedSource }

        let asset = AVURLAsset(url: source)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw ConvertError.noAudioTrack }

        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)

        let baseName = source.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
        let outputURL = outputDir.appendingPathComponent(
            "\(baseName)-\(format.rawValue)-\(UUID().uuidString).\(format.fileExtension)"
        )
        try? FileManager.default.removeItem(at: outputURL)

        switch format {
        case .m4a:
            try await exportM4A(asset: asset, to: outputURL)
        default:
            let pcm = try await readPCM(asset: asset, track: track, sampleRate: format.sampleRate)
            try encodeSilk(pcm: pcm, format: format, to: outputURL)
            // 复用这份 PCM 预热播放缓存：试听刚生成的语音时直接命中 WAV，
            // 不必再解码一遍 SILK（iOS 播放器不支持 SILK，转 WAV 无法绕过，
            // 但至少把解码从「每次试听」变成「转换时一次」）。
            SLVoiceConverter.primeCache(for: outputURL, pcm: pcm, sampleRate: format.sampleRate)
        }

        let size = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return Converted(
            url: outputURL,
            sourceName: source.lastPathComponent,
            format: format,
            durationText: seconds.isFinite && seconds > 0
                ? String(format: "%.1f 秒", seconds)
                : "—",
            sizeText: ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        )
    }

    // MARK: - PCM

    private static func readPCM(asset: AVAsset, track: AVAssetTrack, sampleRate: Int) async throws -> Data {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw ConvertError.readerFailed(error.localizedDescription)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: settings)
        guard reader.canAdd(output) else {
            throw ConvertError.readerFailed("无法创建 PCM 读取器")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw ConvertError.readerFailed(reader.error?.localizedDescription ?? "未知错误")
        }

        var pcm = Data()
        let maxBytes = sampleRate * 2 * 60 * 10 // 最多 10 分钟单声道 16-bit
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length: Int = 0
            var pointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(block,
                                                     atOffset: 0,
                                                     lengthAtOffsetOut: nil,
                                                     totalLengthOut: &length,
                                                     dataPointerOut: &pointer)
            guard status == kCMBlockBufferNoErr, let pointer, length > 0 else { continue }
            pointer.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
                pcm.append(bytes, count: length)
            }
            if pcm.count > maxBytes { throw ConvertError.tooLong }
        }

        if reader.status == .failed {
            throw ConvertError.readerFailed(reader.error?.localizedDescription ?? "未知错误")
        }
        guard !pcm.isEmpty else { throw ConvertError.noAudioTrack }
        return pcm
    }

    // MARK: - SILK

    private static func encodeSilk(pcm: Data, format: OutputFormat, to url: URL) throws {
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { throw ConvertError.noAudioTrack }

        var samples = [Int16](repeating: 0, count: count)
        pcm.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: Int16.self)
            samples.withUnsafeMutableBufferPointer { destination in
                if let src = source.baseAddress, let dst = destination.baseAddress {
                    dst.update(from: src, count: min(source.count, destination.count))
                }
            }
        }

        var outPtr: UnsafeMutablePointer<UInt8>?
        var outLength: Int = 0
        let code = samples.withUnsafeBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return SLSilkEncodePCM(base,
                                   buffer.count,
                                   Int32(format.sampleRate),
                                   Int32(format.bitRate),
                                   Int32(format.headerMode),
                                   &outPtr,
                                   &outLength)
        }
        guard code == 0, let out = outPtr, outLength > 0 else {
            if let p = outPtr { SLSilkFreeData(p) }
            throw ConvertError.encodeFailed(Int(code))
        }
        defer { SLSilkFreeData(out) }

        do {
            try Data(bytes: out, count: outLength).write(to: url, options: .atomic)
        } catch {
            throw ConvertError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - M4A

    private static func exportM4A(asset: AVAsset, to url: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw ConvertError.exportFailed("系统不支持 M4A 导出")
        }
        session.outputURL = url
        session.outputFileType = .m4a
        session.shouldOptimizeForNetworkUse = true
        session.metadata = nil

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.exportAsynchronously {
                switch session.status {
                case .completed:
                    continuation.resume()
                case .failed:
                    continuation.resume(throwing: ConvertError.exportFailed(
                        session.error?.localizedDescription ?? "未知错误"
                    ))
                case .cancelled:
                    continuation.resume(throwing: ConvertError.exportFailed("已取消"))
                default:
                    continuation.resume(throwing: ConvertError.exportFailed("导出状态异常"))
                }
            }
        }
    }
}
