// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WeChatConnectorHelper",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "wechat-connector-helper", targets: ["WeChatConnectorHelper"])
    ],
    targets: [
        .executableTarget(
            name: "WeChatConnectorHelper",
            path: "Sources/WeChatConnectorHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
            ]
        ),
        .testTarget(
            name: "WeChatConnectorHelperTests",
            dependencies: ["WeChatConnectorHelper"]
        )
    ]
)
