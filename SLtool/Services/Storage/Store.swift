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
        guard let data = try? JSONEncoder.sl.encode(value) else { return }
        try? data.write(to: url(for: name), options: [.atomic, .completeFileProtection])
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