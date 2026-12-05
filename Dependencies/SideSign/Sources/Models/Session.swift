//
//  Session.swift
//  SideSign
//
//  Created by Magesh K on 30/08/26.
//  Copyright © 2026 SideSign. All rights reserved.
//

import Foundation

public struct Session: Sendable, Codable, Equatable, Hashable {
    public var dsid: String
    public var authToken: String
    public var anisetteData: AnisetteData
    public var xcodeVersion: String
    public var machinePassword: String?
    public var creationDate: Date?
    public var expirationDate: Date?
    public var timeToLive: TimeInterval?

    /// GrandSlam 长效票据：令牌过期后可用它换取新的 App Token，
    /// 不需要密码、不触发两步验证。旧版本存档没有这三个字段，解码后为 nil。
    public var idmsToken: String?
    public var sessionKey: Data?
    public var identityCookie: Data?

    public var isValid: Bool {
        guard let expirationDate = expirationDate else { return true }
        return Date() < expirationDate
    }

    public var isExpired: Bool {
        !isValid
    }

    /// 长效票据是否齐全。齐全才值得走 apptokens 免密刷新。
    public var hasGrandSlamTicket: Bool {
        idmsToken?.isEmpty == false
            && sessionKey?.isEmpty == false
            && identityCookie?.isEmpty == false
    }

    public init(
        dsid: String,
        authToken: String,
        anisetteData: AnisetteData,
        xcodeVersion: String,
        machinePassword: String? = nil,
        creationDate: Date? = nil,
        expirationDate: Date? = nil,
        timeToLive: TimeInterval? = nil,
        idmsToken: String? = nil,
        sessionKey: Data? = nil,
        identityCookie: Data? = nil
    ) {
        self.dsid = dsid
        self.authToken = authToken
        self.anisetteData = anisetteData
        self.xcodeVersion = xcodeVersion
        self.machinePassword = machinePassword
        self.creationDate = creationDate
        self.expirationDate = expirationDate
        self.timeToLive = timeToLive
        self.idmsToken = idmsToken
        self.sessionKey = sessionKey
        self.identityCookie = identityCookie
    }
}
