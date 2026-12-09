import Foundation

/// 本工具自身各功能产生的缓存。统一登记在这里，缓存清理页按功能展示，
/// 用户能看清「这是哪个功能的文件」，而不是只看到一串临时目录。
struct ToolCacheItem: Identifiable, Hashable {
    let id: String
    let name: String
    let detail: String
    let directory: URL

    /// 当前磁盘占用。目录很小，统计开销可忽略。
    var bytes: Int64 { AppPaths.sizeOfDirectory(directory) }
}

enum ToolCacheRegistry {
    static var items: [ToolCacheItem] {
        [
            ToolCacheItem(id: "audio-convert",
                          name: "音频转换",
                          detail: "转换生成的语音 / M4A 输出文件（文件列表缓存）。清理后音频转换列表会一起清空。",
                          directory: SLMediaConverter.cacheDirectory),
            ToolCacheItem(id: "voice-decode",
                          name: "语音播放",
                          detail: ".aud / .amr 解码后的 WAV 缓存。清理后再次播放会重新解码。",
                          directory: SLVoiceConverter.cacheDirectory)
        ]
    }

    /// 按功能清理：音频转换还会同步清掉持久化列表，其它工具只删缓存文件。
    @discardableResult
    static func clean(_ item: ToolCacheItem) -> Int64 {
        let freed = item.bytes
        switch item.id {
        case "audio-convert":
            SLMediaConverter.clearCache()
            AudioConvertView.clearPersistedEntries()
        case "voice-decode":
            SLVoiceConverter.clearCache()
        default:
            try? FileManager.default.removeItem(at: item.directory)
            try? FileManager.default.createDirectory(at: item.directory,
                                                     withIntermediateDirectories: true)
        }
        return freed
    }
}
