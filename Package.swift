// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "velocipod",
    platforms: [.iOS(.v27), .macOS(.v27)],
    products: [.executable(name: "velocipod", targets: ["App"])],
    targets: [
        .target(name: "Core"),
        .executableTarget(name: "App", dependencies: ["Core"]),
    ]
)
