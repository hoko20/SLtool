//
//  MinimuxerConstants.swift
//  Minimuxer
//
//  Created by Magesh K on 4/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

public enum MinimuxerConstants {
    public static let lockdowndPort: UInt16 = 62078     // lockdown daemon port
    public static let remotePairingPort: UInt16 = 49152 // RemotePairing daemon port
    
    public static let appName = "minimuxer"

    public static let usbmuxdHost = "127.0.0.1"
    public static let usbmuxdPort: UInt16 = 27015       // usbmux daemon port
    public static let usbmuxdSocket = "\(usbmuxdHost):\(usbmuxdPort)"

    public static let empServerHost = "127.0.0.1"
    public static let empServerPort: UInt16 = 51820     // default EMProxy WireGuard loopback port
    
    public static let vpnHandshakeTimeoutNs: UInt64 = 10_000_000_000
    
    public static let deviceFetchTimeoutMs: UInt16 = 5000
    public static var defaultTCPProbeTimeoutMs: Int = 250
    
    public static let pkgPath = "PublicStaging"
    public static let usbmuxdEnvKey = "USBMUXD_SOCKET_ADDRESS"

    // 允许宿主 App 通过 UserDefaults 覆盖下载地址（例如使用国内镜像）
    private static func override(_ key: String, _ fallback: String) -> String {
        if let value = UserDefaults.standard.string(forKey: key), !value.isEmpty { return value }
        return fallback
    }

    public static var pre17VersionsURL: String {
        override("Minimuxer.pre17VersionsURL",
                 "https://raw.githubusercontent.com/jkcoxson/JitStreamer/master/versions.json")
    }
    public static var ddiImageURL: String {
        override("Minimuxer.ddiImageURL",
                 "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg")
    }
    public static var ddiTrustcacheURL: String {
        override("Minimuxer.ddiTrustcacheURL",
                 "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/Image.dmg.trustcache")
    }
    public static var ddiManifestURL: String {
        override("Minimuxer.ddiManifestURL",
                 "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Personalized/BuildManifest.plist")
    }

    // WirelessPair Constants
    public static let defaultHostName = "SideStore"
    public static let defaultHostModel = "Mac17,7"
    public static let defaultBindPort: UInt16 = 0
    public static let defaultAdDomain = ""
    public static let remotePairingDaemonServiceType = "_remotepairing._tcp."
    public static let remotePairingPairableHostServiceType = "_remotepairing-pairable-host._tcp."
    public static let remotePairingManualPairingServiceType = "_remotepairing-manual-pairing._tcp."
    public static let defaultRPPairingFileName = "rp_pairing_file.plist"
    public static let rpPairingFileSuffix = "_rp.plist"

    // UsbmuxdProxyServer Constants
    public static let deviceAttach = "Attached"
    public static let deviceDetach = "Detached"
    public static let usbmuxMaxPacketBufferLength = 4095
    public static let usbmuxHeaderLen = 16

    // Sleep timeouts
    public static let heartbeatInterval: UInt64 = 1000

    // Packet Configuration
    public static let maxPacketSize = 1024
    public static let packetHeaderLen = 16
}
