import Foundation
import SideSign

/// SideStore 的「天生一致」其实是两件事叠起来的：
///
///   1. 用**自己管理的那张证书**签自己（每次续签都重签自身、覆盖安装）；
///   2. 到期之前**自己就把自己续了**，不需要用户记得点任何按钮。
///
/// 第 1 件 SLtool 已经能做到（设置 → 容器签名证书 → 重签并重装自身）。
/// 少了第 2 件，就会出现「装完一致了，7 天后描述文件过期、重装一次又漂移」。
/// 这个文件负责第 2 件：算出「什么时候该续」，以及记录续签结果。
///
/// 判定依据不是证书本身（免费账号的**开发者证书**通常有一年），
/// 而是宿主包里 `embedded.mobileprovision` 的过期时间 —— 免费账号只有 7 天，
/// 它一到期整个 App 都打不开，这才是真正的死线。
enum SelfRenew {
    // MARK: - 开关与记录

    private static let enabledKey = "selfRenew.enabled"
    private static let alignedKey = "selfRenew.aligned"
    private static let lastSuccessKey = "selfRenew.lastSuccess"
    private static let lastAttemptKey = "selfRenew.lastAttempt"
    private static let lastFailureKey = "selfRenew.lastFailure"
    private static let injectedExpiryKey = "selfRenew.injectedExpiry"

    private static var defaults: UserDefaults { .standard }

    /// 默认开启：这就是「跟 SideStore 一样」的关键，不该让用户再去找开关。
    static var isEnabled: Bool {
        get { defaults.object(forKey: enabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: enabledKey) }
    }

    /// 是否已经成功用「容器那张证书」重签过自身。
    /// 只有为 true 才谈得上「宿主 == 容器证书」；否则第一次仍然需要一次对齐安装。
    static var hasAligned: Bool {
        get { defaults.bool(forKey: alignedKey) }
        set { defaults.set(newValue, forKey: alignedKey) }
    }

    static var lastSuccess: Date? { defaults.object(forKey: lastSuccessKey) as? Date }
    static var lastAttempt: Date? { defaults.object(forKey: lastAttemptKey) as? Date }
    static var lastFailure: String? { defaults.string(forKey: lastFailureKey) }

    /// 自动「对齐安装」只允许对同一个 build 自动做一次。
    ///
    /// 原因很实际：对齐会覆盖安装 SLtool 自身，装完进程必然被杀。
    /// 如果对齐后身份还是不一致（安装没生效、被安装器改写、或内核另有原因），
    /// 那么每次冷启动都会再自动装一次 —— 用户看到的现象就是「一打开就闪退」。
    /// 所以自动对齐每个 build 只给一次机会，之后必须用户手动点。
    private static let alignAttemptKey = "selfRenew.alignBuild"

    static func canAutoAlign(build: String = AppVersion.build) -> Bool {
        (defaults.string(forKey: alignAttemptKey) ?? "") != build
    }

    static func markAutoAlignAttempt(build: String = AppVersion.build) {
        defaults.set(build, forKey: alignAttemptKey)
    }

    /// 失败后冷却，避免「失败 → 立刻重试 → 再失败」反复装自己。
    static let cooldown: TimeInterval = 20 * 60

    static var isCoolingDown: Bool {
        guard let lastAttempt else { return false }
        return Date().timeIntervalSince(lastAttempt) < cooldown
    }

    /// 成功续签后 12 小时内不再动。描述文件没真正换新（门户返回旧的那份）时，
    /// 这一条能挡住「每次回到前台都重装一遍」。
    static var recentlySucceeded: Bool {
        guard let lastSuccess else { return false }
        return Date().timeIntervalSince(lastSuccess) < 12 * 3600
    }

    static func markAttempt() {
        defaults.set(Date(), forKey: lastAttemptKey)
    }

    static func markSuccess() {
        defaults.set(Date(), forKey: lastSuccessKey)
        defaults.removeObject(forKey: lastFailureKey)
    }

    static func markFailure(_ text: String) {
        defaults.set(text, forKey: lastFailureKey)
    }

    /// 只注入描述文件（不重装）后，宿主包里的 embedded.mobileprovision 仍是旧的。
    /// 记下新文件的到期时间，供界面和自动续签判断使用；它比旧文件晚才生效。
    static func recordInjectedProfile(_ profile: ProvisioningProfile) {
        defaults.set(profile.expirationDate, forKey: injectedExpiryKey)
    }

    static var injectedExpiry: Date? {
        defaults.object(forKey: injectedExpiryKey) as? Date
    }

    // MARK: - 到期时间

    struct Expiry {
        let date: Date
        /// 界面上的说明，例如「SLtool 的描述文件」
        let label: String
    }

    /// 宿主（SLtool 本体）当前生效的描述文件。
    /// 必须按宿主 .app 路径读：进过容器之后 Bundle.main 指向的是 guest。
    static func hostProfile() -> ProvisioningProfile? {
        guard let dir = HostIdentity.bundlePath else { return nil }
        let url = URL(fileURLWithPath: dir).appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? ProvisioningProfile(data: data)
    }

    /// 所有会「到期就开不了 App」的时间点，按先后排序
    static func expiries() -> [Expiry] {
        var list: [Expiry] = []
        // 注入式续签不会改写宿主的 embedded.mobileprovision，
        // 所以取「包内文件」和「最近注入文件」里更晚的那个。
        let embedded = hostProfile()?.expirationDate
        if let date = [embedded, injectedExpiry].compactMap({ $0 }).max() {
            list.append(Expiry(date: date, label: "SLtool 的描述文件"))
        }
        if let record = CertificateService.shared.stored(), !record.isExpired {
            list.append(Expiry(date: record.expiry, label: "容器签名证书"))
        }
        return list.sorted { $0.date < $1.date }
    }

    static func earliest() -> Expiry? { expiries().first }

    /// 提前多久续。7 天的描述文件提前 30 小时；长周期的提前几天。
    static func leadTime(for expiry: Date, now: Date = Date()) -> TimeInterval {
        let remaining = expiry.timeIntervalSince(now)
        if remaining <= 10 * 86400 { return 30 * 3600 }   // 免费账号 7 天描述文件
        if remaining <= 40 * 86400 { return 3 * 86400 }   // 一个月档
        return 7 * 86400                                   // 一年档
    }

    /// 下一次该自动续签的时间
    static func nextDate() -> Date? {
        guard let first = earliest() else { return nil }
        return first.date.addingTimeInterval(-leadTime(for: first.date))
    }

    /// 现在是否已经进入续签窗口
    static func due(now: Date = Date()) -> Expiry? {
        guard let first = earliest() else { return nil }
        return first.date.timeIntervalSince(now) <= leadTime(for: first.date, now: now) ? first : nil
    }

    // MARK: - 文案

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func remainingText(_ date: Date, now: Date = Date()) -> String {
        let seconds = date.timeIntervalSince(now)
        if seconds <= 0 { return "已过期" }
        if seconds >= 86400 { return "还剩 \(Int(seconds / 86400)) 天" }
        return "还剩 \(max(1, Int(seconds / 3600))) 小时"
    }
}
