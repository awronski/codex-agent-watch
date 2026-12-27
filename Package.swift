// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentWatch",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "AgentWatch", targets: ["AgentWatch"])],
    targets: [
        .target(name: "AgentWatchCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "AgentWatchUI", dependencies: ["AgentWatchCore"]),
        .executableTarget(name: "AgentWatch", dependencies: ["AgentWatchUI"]),
        .testTarget(name: "AgentWatchTests", dependencies: ["AgentWatchCore", "AgentWatchUI"])
    ]
)
