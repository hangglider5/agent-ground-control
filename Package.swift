// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentGroundControl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GroundControlModel", targets: ["GroundControlModel"]),
        .library(name: "SystemSupport", targets: ["SystemSupport"]),
        .library(name: "RuntimeObserver", targets: ["RuntimeObserver"]),
        .library(name: "DemoLab", targets: ["DemoLab"]),
        .executable(name: "agent-fixture", targets: ["AgentFixture"]),
    ],
    targets: [
        .target(name: "GroundControlModel"),
        .target(name: "SystemSupport", dependencies: ["GroundControlModel"]),
        .target(name: "RuntimeObserver", dependencies: ["GroundControlModel", "SystemSupport"]),
        .target(name: "DemoLab", dependencies: ["GroundControlModel", "SystemSupport"]),
        .executableTarget(name: "AgentFixture", dependencies: ["DemoLab", "SystemSupport"]),
        .testTarget(name: "GroundControlModelTests", dependencies: ["GroundControlModel"]),
        .testTarget(
            name: "RuntimeObserverTests",
            dependencies: ["RuntimeObserver", "SystemSupport", "GroundControlModel", "DemoLab"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
