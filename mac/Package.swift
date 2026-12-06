// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AuraEQ",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AuraEQ", targets: ["AuraEQ"])
    ],
    targets: [
        .executableTarget(
            name: "AuraEQ",
            path: "Sources/AuraEQ",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("WebKit")
            ]
        )
    ]
)
