// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "VocelloMetal4Core",
    platforms: [
        .macOS(.v26),
        .iOS(.v26),
    ],
    products: [
        .library(
            name: "VocelloMetal4Core",
            targets: ["VocelloMetal4Core"]
        ),
    ],
    targets: [
        .target(
            name: "VocelloMetal4Core",
            path: "Sources/VocelloMetal4Core",
            exclude: [
                "Shaders",
                "ExactKernels",
            ],
            swiftSettings: [
                .treatAllWarnings(as: .error),
                .strictMemorySafety(),
                .enableUpcomingFeature("MemberImportVisibility"),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
            ]
        ),
        .testTarget(
            name: "VocelloMetal4CoreTests",
            dependencies: ["VocelloMetal4Core"],
            path: "Tests/VocelloMetal4CoreTests",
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
