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
        let fileURL = url(for: name)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        do {
            return try JSONDecoder.sl.decode(type, from: data)
        } catch {
            // 解码失败 ≠ 没有数据。
            // 以前这里直接 return nil，调用方按"首次启动"处理，紧接着 persist()
            // 把空数组写回去，旧记录彻底蒸发（最坏情况是一夜丢掉全部安装记录）。
            // 现在先把损坏文件改名留档，再返回 nil；用 NSLog 而不是 LogStore，
            // 避免在锁内调用 ObservableObject。
            let stamp = Int(Date().timeIntervalSince1970)
            let backup = fileURL.deletingLastPathComponent()
                .appendingPathComponent("\(name).corrupt-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            NSLog("[SLtool] Store 解码失败（%@）：%@；已留档 %@",
                  name, error.localizedDescription, backup.lastPathComponent)
            return nil
        }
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