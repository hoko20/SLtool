import Foundation

/// Apple 设备验证（X-Apple-AMD）状态。按设备 GUID 存储，与账号无关。
struct SLStoreProofRecord: Codable, Equatable, Sendable {
    var identifier: String
    var files: [String: String]
    var updatedAt: Date = Date()
}

/// 设备验证状态持久化。落在 AppPaths.store，独立于钥匙串的账号凭据。
enum SLStoreProofStore {
    private static let maxEntries = 8
    private static var fileURL: URL {
        AppPaths.store.appendingPathComponent("store-proof-v1.json", isDirectory: false)
    }

    static func load() -> [String: SLStoreProofRecord] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: SLStoreProofRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func save(_ records: [String: SLStoreProofRecord]) {
        let trimmed: [String: SLStoreProofRecord]
        if records.count > maxEntries {
            let kept = records.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxEntries)
            trimmed = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        } else {
            trimmed = records
        }
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        try? FileManager.default.createDirectory(at: AppPaths.store, withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
