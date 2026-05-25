// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "lut_application",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "LUTEngine", targets: ["LUTEngine"]),
        .executable(name: "lutbake", targets: ["lutbake"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(
            name: "LUTEngine"
        ),
        .executableTarget(
            name: "lutbake",
            dependencies: [
                "LUTEngine",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "LUTEngineTests",
            dependencies: ["LUTEngine"]
        ),
    ]
)
