import Foundation
import SideSign

/// Apple ID 登录、2FA、团队列表。
final class AuthService {
    static let shared = AuthService()

    private let portal = DeveloperPortal()

    func signIn(appleID: String,
                password: String,
                anisetteServer: String,
                verification: DeveloperPortal.VerificationHandler?) async throws -> (account: Account, session: Session) {
        let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SLToolError.message("请输入 Apple ID") }
        guard !password.isEmpty else { throw SLToolError.message("请输入密码") }

        LogStore.shared.info("请求 Anisette 数据…")
        let anisette = try await AnisetteService.shared.fetch(server: anisetteServer)

        LogStore.shared.info("开始登录 \(trimmed)")
        let auth = try await portal.authenticate(appleID: trimmed,
                                                 password: password,
                                                 anisetteData: anisette,
                                                 xcodeVersion: "16.0",
                                                 verificationHandler: verification)
        LogStore.shared.info("登录成功：\(auth.account.appleID)")
        return (auth.account, auth.session)
    }

    func teams(for account: Account, session: Session) async throws -> [Team] {
        let list = try await portal.fetchTeams(for: account, session: session)
        LogStore.shared.info("获取到 \(list.count) 个团队")
        return list
    }

    func refreshAccount(session: Session) async throws -> Account {
        try await portal.fetchAccount(session: session)
    }

    /// 免费账号优先，其余取第一个
    static func preferredTeam(from teams: [Team]) -> Team? {
        teams.first(where: { $0.type == .free }) ?? teams.first
    }
}