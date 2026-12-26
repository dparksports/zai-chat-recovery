// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Z.ai Chat Recovery contributors

import PackageDescription

let package = Package(
    name: "ZaiChatRecoveryMac",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "ZaiChatRecoveryMac", targets: ["ZaiChatRecoveryMac"])
    ],
    targets: [
        .executableTarget(
            name: "ZaiChatRecoveryMac",
            path: "Sources/ZaiChatRecoveryMac",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
