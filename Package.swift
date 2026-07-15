// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentGroundControl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GroundControlModel", targets: ["GroundControlModel"]),
        .library(name: "SystemSupport", targets: ["SystemSupport"]),
        .library(name: "RuntimeObserver", targets: ["RuntimeObserver"]),
        .library(name: "OwnershipGraph", targets: ["OwnershipGraph"]),
        .library(name: "RuleEngine", targets: ["RuleEngine"]),
        .library(name: "ActionPlanner", targets: ["ActionPlanner"]),
        .library(name: "NativeExecutor", targets: ["NativeExecutor"]),
        .library(name: "DemoLab", targets: ["DemoLab"]),
        .executable(name: "agent-fixture", targets: ["AgentFixture"]),
    ],
    targets: [
        .target(name: "GroundControlModel"),
        .target(name: "SystemSupport", dependencies: ["GroundControlModel"]),
        .target(name: "RuntimeObserver", dependencies: ["GroundControlModel", "SystemSupport"]),
        .target(name: "OwnershipGraph", dependencies: ["GroundControlModel", "RuntimeObserver"]),
        .target(name: "RuleEngine", dependencies: ["GroundControlModel", "OwnershipGraph"]),
        .target(
            name: "ActionPlanner",
            dependencies: ["GroundControlModel", "OwnershipGraph", "RuleEngine", "SystemSupport"]
        ),
        .target(
            name: "NativeExecutor",
            dependencies: ["GroundControlModel", "ActionPlanner", "SystemSupport"]
        ),
        .target(name: "DemoLab", dependencies: ["GroundControlModel", "SystemSupport"]),
        .executableTarget(name: "AgentFixture", dependencies: ["DemoLab", "SystemSupport"]),
        .testTarget(name: "GroundControlModelTests", dependencies: ["GroundControlModel"]),
        .testTarget(
            name: "RuntimeObserverTests",
            dependencies: ["RuntimeObserver", "SystemSupport", "GroundControlModel", "DemoLab"]
        ),
        .testTarget(
            name: "OwnershipGraphTests",
            dependencies: ["OwnershipGraph", "RuntimeObserver", "GroundControlModel", "RuleEngine"]
        ),
        .testTarget(
            name: "RuleEngineTests",
            dependencies: ["RuleEngine", "OwnershipGraph", "GroundControlModel"]
        ),
        .testTarget(
            name: "ActionPlannerTests",
            dependencies: ["ActionPlanner", "GroundControlModel", "SystemSupport"]
        ),
        .testTarget(
            name: "NativeExecutorTests",
            dependencies: ["NativeExecutor", "ActionPlanner", "GroundControlModel", "SystemSupport"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
