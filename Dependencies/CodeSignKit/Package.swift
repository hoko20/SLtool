// swift-tools-version:5.9

import PackageDescription

// SLtool 本地 fork：仅保留 library target。
// 相对上游 (mahee96/CodeSignKit) 的改动：
//   MachOSigner / CodeSigner 增加 forceMainBinary，为 dylibify 后的容器主程序
//   写入 CS_EXECSEG_MAIN_BINARY，否则 iOS 26 内核 F_ADDFILESIGS_RETURN 返回 EPERM。
// 去掉了用不到的 CLI / test target 和远程 OpenSSL binary target，避免多余下载。
let package = Package(
    name: "CodeSignKit",
    platforms: [
        .iOS(.v14),
        .macOS(.v11),
        .tvOS(.v14),
        .watchOS(.v7),
        .visionOS(.v1)
    ],
    products: [
        .library(
            name: "CodeSignKit",
            targets: ["CodeSignKit"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "4.3.1"),
        .package(url: "https://github.com/apple/swift-asn1.git",   exact: "1.6.0")
    ],
    targets: [
        .target(
            name: "CodeSignKit",
            dependencies: [
                .product(name: "Crypto",        package: "swift-crypto"),
                .product(name: "CryptoExtras",  package: "swift-crypto"),
                .product(name: "SwiftASN1",     package: "swift-asn1")
            ],
            path: "Sources"
        )
    ]
)
