// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "KokoroReader",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "KokoroReaderCore",
            targets: ["KokoroReaderCore"]
        ),
        .executable(
            name: "KokoroReader",
            targets: ["KokoroReaderApp"]
        )
    ],
    targets: [
        .target(
            name: "KokoroReaderCore",
            dependencies: [],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "KokoroReaderApp",
            dependencies: ["KokoroReaderCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("QuartzCore")
            ]
        ),
        // Zero-dependency test runner (works with macOS Command Line Tools without full Xcode)
        .executableTarget(
            name: "KokoroReaderSelfTest",
            dependencies: ["KokoroReaderCore"],
            path: "Tests/KokoroReaderSelfTest"
        )
    ]
)
