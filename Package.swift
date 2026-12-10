// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Autospeak",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "AutospeakCore",
            targets: ["AutospeakCore"]
        ),
        .executable(
            name: "AutospeakApp",
            targets: ["AutospeakApp"]
        )
    ],
    targets: [
        .target(
            name: "AutospeakCore",
            path: "Sources/AutospeakCore",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("Foundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "AutospeakApp",
            dependencies: ["AutospeakCore"],
            path: "Sources/AutospeakApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Vision")
            ]
        ),
        .testTarget(
            name: "AutospeakAppTests",
            dependencies: ["AutospeakApp"]
        ),
        .testTarget(
            name: "AutospeakCoreTests",
            dependencies: ["AutospeakCore"],
            path: "Tests/AutospeakCoreTests"
        )
    ]
)
