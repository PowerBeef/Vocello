// swift-tools-version:6.2
import PackageDescription

// Vocello 4.0 first-party Qwen3 facade package (Metal 4 only; MLX retired in R400-07).
let package = Package(
    name: "MLXAudio",
    platforms: [.macOS(.v26), .iOS(.v26)],
    products: [
        .library(name: "VocelloQwen3Core", targets: ["VocelloQwen3Core"]),
    ],
    dependencies: [
        .package(path: "../VocelloMetal4Core"),
    ],
    targets: [
        .target(
            name: "VocelloQwen3Core",
            dependencies: [
                .product(name: "VocelloMetal4Core", package: "VocelloMetal4Core"),
            ],
            path: "Sources/VocelloQwen3Core",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                .strictMemorySafety(),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
        .testTarget(
            name: "Qwen3RuntimeTests",
            dependencies: [
                "VocelloQwen3Core",
                .product(name: "VocelloMetal4Core", package: "VocelloMetal4Core"),
            ],
            path: "Tests/Qwen3RuntimeTests",
            swiftSettings: [
                .treatAllWarnings(as: .error),
                .strictMemorySafety(),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
    ]
)
