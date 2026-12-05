// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ClaudeNative",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "ClaudeNative", targets: ["ClaudeNative"])
    ],
    targets: [
        .executableTarget(
            name: "ClaudeNative",
            path: "Sources/ClaudeNative",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("WebKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
