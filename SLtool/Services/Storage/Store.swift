import Foundation

/// 极简 JSON 持久化。数据量很小，不需要 Core Data。
final class Store {
    static let shared = Store()

    private let lock = NSLock()

    func url(for name: String) -> URL {
        AppPaths.support.appendingPathComponent("\(name).json")
    }

    func read<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url(for: name)) else { return nil }
        return try? JSONDecoder.sl.decode(type, from: data)
    }

    func write<T: Encodable>(_ value: T, to name: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? JSONEncoder.sl.encode(value) else {
            LogStore.shared.error("存储编码失败：\(name)")
            return
        }
        let target = url(for: name)
        // 关键：不能用 .completeFileProtection。
        // 设备一锁屏，这个保护等级的文件就不可读写 —— 删除时写回去会抛 EPERM，
        // 于是记录留在旧值上，用户重开应用发现「删掉的又回来了」。
        // UntilFirstUserAuthentication 既加密，又能在锁屏/后台正常读写。
        do {
            try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return
        } catch {
            LogStore.shared.warn("存储写入失败（\(name)）：\(error.localizedDescription)，改用普通写入重试")
        }
        do {
            try data.write(to: target, options: [.atomic])
        } catch {
            LogStore.shared.error("存储写入彻底失败（\(name)）：\(error.localizedDescription)")
        }
    }

    func remove(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url(for: name))
    }
}

extension JSONEncoder {
    static var sl: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var sl: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}