// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Archive",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Archive", targets: ["Archive"])
    ],
    targets: [
        .target(
            name: "ArchiveCore",
            path: "Sources/ArchiveCore"
        ),
        .target(
            name: "ArchiveQuickLook",
            dependencies: ["ArchiveCore"],
            path: "Sources/ArchiveQuickLook",
            swiftSettings: [
                .unsafeFlags(["-Osize"])
            ]
        ),
        .executableTarget(
            name: "Archive",
            dependencies: ["ArchiveCore"],
            path: "Sources/Archive",
            swiftSettings: [
                .unsafeFlags(["-Osize"])
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-dead_strip"])
            ]
        ),
        .testTarget(
            name: "ArchiveCoreTests",
            dependencies: ["ArchiveCore"],
            path: "Tests/ArchiveCoreTests"
        )
    ]
)
