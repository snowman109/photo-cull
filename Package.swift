// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "PhotoCull",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "PhotoCullCore",
            path: "Sources/PhotoCullCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PhotoCull",
            dependencies: ["PhotoCullCore"],
            path: "Sources/PhotoCull",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "xmptest",
            dependencies: ["PhotoCullCore"],
            path: "Sources/xmptest",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
