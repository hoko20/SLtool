import Foundation

/// 点分版本号比较：按段逐个比数字（1.10 > 1.9，2.0 == 2.0.0）。
/// 用于「已装应用检查更新」判断商店版本是否比本机新。
enum SLVersionOrder {
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = parts(candidate), b = parts(current)
        guard !a.isEmpty, !b.isEmpty else { return false }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    private static func parts(_ version: String) -> [Int] {
        let trimmed = version.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }
        var result: [Int] = []
        for part in trimmed.split(separator: ".", omittingEmptySubsequences: false) {
            // "3b2" 按 3 处理；没有前导数字则停止比较。
            let digits = part.prefix { $0.isASCII && $0.isNumber }
            guard let value = Int(digits) else { return result }
            result.append(value)
        }
        return result
    }
}
