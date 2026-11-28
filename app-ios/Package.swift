// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "velocipod",
    platforms: [.iOS(.v27), .macOS(.v27)],
    dependencies: [
        .package(url: "https://github.com/smirea/sync-engine", branch: "master"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.11.1"),
    ],
    targets: [
        .target(
            name: "Core",
            dependencies: [
                .product(name: "SyncEngine", package: "sync-engine"),
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            path: "Sources/Core"
        ),
        .testTarget(
            name: "CoreTests",
            dependencies: ["Core"],
            path: "CoreTests"
        ),
    ]
)
