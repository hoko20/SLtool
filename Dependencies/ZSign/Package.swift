// swift-tools-version:5.9

import PackageDescription

/// LiveContainer 自带的 zsign 签名器（照搬 LiveContainer/LiveContainer 的 ZSign/ 目录）。
/// 宿主 SLtool 由 SideSign / CodeSignKit 签，但 guest 必须和 LiveContainer 一样用 zsign：
/// 这两套签名器写出的 CodeDirectory / SuperBlob 结构不同，内核在 dlopen 阶段只认 zsign 的。
let package = Package(
    name: "ZSign",
    platforms: [.iOS(.v15)],
    products: [
        .library(name: "ZSign", targets: ["ZSign"])
    ],
    targets: [
        // 和 CodeSignKit 上游用的同一份 OpenSSL XCFramework（3.6.2000）。
        .binaryTarget(
            name: "OpenSSL",
            url: "https://github.com/krzyzanowskim/OpenSSL/releases/download/3.6.2000/OpenSSL.xcframework.zip#CodeSignKit",
            checksum: "37846a8bd302cb2443eff47f1045ab844d0cd40bf82cc6159cfad9aa5c3eff9e"
        ),
        .target(
            name: "ZSign",
            dependencies: ["OpenSSL"],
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
                .unsafeFlags(["-std=c++17"]),
            ]
        )
    ]
)
