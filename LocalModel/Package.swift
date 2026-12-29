// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "AutospeakInference",
    platforms: [.macOS(.v14)],
    targets: [
        .binaryTarget(name: "llama", url: "https://github.com/ggml-org/llama.cpp/releases/download/b13344/llama-b13344-xcframework.zip",
                      checksum: "736279b0fffdb50ff201a68c856cef34fa1dbf375bff588950e97be7e637e7f5"),
        .executableTarget(name: "AutospeakInference", dependencies: ["llama"]),
        .testTarget(name: "AutospeakInferenceTests", dependencies: ["AutospeakInference"])
    ]
)
