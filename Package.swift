// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Magic",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MagicCore", targets: ["MagicCore"]),
        .executable(name: "Magic", targets: ["Magic"])
    ],
    targets: [
        .target(
            name: "MagicCore",
            path: "Sources/MagicCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "Magic",
            dependencies: ["MagicCore"],
            path: "Sources/Magic",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "MagicCoreTests",
            dependencies: ["MagicCore"],
            path: "Tests/MagicCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
