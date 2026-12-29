// swift-tools-version: 6.2
import PackageDescription

// Swift 6.3 wants `unsafe` on standard library calls that Swift 6.4 annotates @safe, and 6.4 refuses
// that marker as unnecessary. Only the CodeQL scan still builds with 6.3 (config/toolchain.json), so
// there this one diagnostic stays a warning. It has to follow `treatAllWarnings`.
#if compiler(>=6.4)
let olderCompilerSettings: [SwiftSetting] = []
#else
let olderCompilerSettings: [SwiftSetting] = [.treatWarning("StrictMemorySafety", as: .warning)]
#endif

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
            ] + olderCompilerSettings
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
