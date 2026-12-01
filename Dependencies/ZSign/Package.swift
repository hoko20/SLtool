// swift-tools-version:5.9

import PackageDescription

/// LiveContainer 自带的 zsign 签名器（照搬 LiveContainer/LiveContainer 的 ZSign/ 目录）。
/// 宿主 SLtool 由 SideSign / CodeSignKit 签，但 guest 必须和 LiveContainer 一样用 zsign。
let package = Package(
    name: "ZSign",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ZSign", targets: ["ZSign"])
    ],
    dependencies: [
        // 复用工程里 GSACryptoKit 已经引入的那份 OpenSSL.xcframework。
        // 自己再声明一份 binaryTarget 会和 RemotePairingKit 的同名 OpenSSL.framework
        // 产生 "Multiple commands produce" 冲突；同一远程 URL 会被 SwiftPM 合并。
        .package(url: "https://github.com/mahee96/RemotePairingKit.git", branch: "main"),
    ],
    targets: [
        .target(
            name: "ZSign",
            dependencies: [
                .product(name: "OpenSSL", package: "RemotePairingKit"),
            ],
            path: "Sources",
            exclude: ["include", "zsigner.h"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("."),
                .headerSearchPath("common"),
            ],
            cxxSettings: [
                .headerSearchPath("."),
                .headerSearchPath("common"),
            ]
        )
    ]
)
