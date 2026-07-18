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
        .library(name: "Persistence", targets: ["Persistence"]),
        .library(name: "DemoLab", targets: ["DemoLab"]),
        .library(name: "LocalProtocol", targets: ["LocalProtocol"]),
        .library(name: "AgentAdapters", targets: ["AgentAdapters"]),
        .library(name: "AgentDaemonCore", targets: ["AgentDaemonCore"]),
        .library(name: "AgentCtlCore", targets: ["AgentCtlCore"]),
        .library(name: "GroundControlUI", targets: ["GroundControlUI"]),
        .executable(name: "agent-fixture", targets: ["AgentFixture"]),
        .executable(name: "agent-browser", targets: ["AgentBrowser"]),
        .executable(name: "agentd", targets: ["AgentDaemon"]),
        .executable(name: "agentctl", targets: ["AgentCtl"]),
        .executable(name: "GroundControlApp", targets: ["GroundControlApp"]),
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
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
        .target(
            name: "Persistence",
            dependencies: ["GroundControlModel", "SystemSupport", "CSQLite"]
        ),
        .target(name: "DemoLab", dependencies: ["GroundControlModel", "SystemSupport"]),
        .target(name: "LocalProtocol", dependencies: ["GroundControlModel", "SystemSupport"]),
        .target(
            name: "AgentAdapters",
            dependencies: ["GroundControlModel", "RuntimeObserver", "SystemSupport", "LocalProtocol"]
        ),
        .target(
            name: "AgentDaemonCore",
            dependencies: [
                "GroundControlModel", "SystemSupport", "RuntimeObserver", "AgentAdapters", "DemoLab",
                "OwnershipGraph", "RuleEngine", "ActionPlanner", "NativeExecutor", "Persistence",
                "LocalProtocol",
            ]
        ),
        .target(
            name: "AgentCtlCore",
            dependencies: ["GroundControlModel", "SystemSupport", "LocalProtocol"]
        ),
        .target(
            name: "GroundControlUI",
            dependencies: ["GroundControlModel", "SystemSupport", "LocalProtocol"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(name: "AgentFixture", dependencies: ["DemoLab", "SystemSupport"]),
        .executableTarget(name: "AgentBrowser", dependencies: ["DemoLab", "SystemSupport"]),
        .executableTarget(name: "AgentDaemon", dependencies: ["AgentDaemonCore"]),
        .executableTarget(name: "AgentCtl", dependencies: ["AgentCtlCore"]),
        .executableTarget(name: "GroundControlApp", dependencies: ["GroundControlUI"]),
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
        .testTarget(
            name: "PersistenceTests",
            dependencies: ["Persistence", "GroundControlModel", "SystemSupport", "CSQLite"]
        ),
        .testTarget(
            name: "LocalProtocolTests",
            dependencies: ["LocalProtocol", "GroundControlModel", "SystemSupport"]
        ),
        .testTarget(
            name: "AgentDaemonTests",
            dependencies: [
                "AgentDaemonCore", "AgentAdapters", "GroundControlModel", "SystemSupport", "RuntimeObserver",
                "OwnershipGraph", "RuleEngine", "Persistence", "LocalProtocol",
            ]
        ),
        .testTarget(
            name: "AgentCtlTests",
            dependencies: ["AgentCtlCore", "GroundControlModel"]
        ),
        .testTarget(
            name: "AgentAdaptersTests",
            dependencies: ["AgentAdapters", "GroundControlModel", "RuntimeObserver", "SystemSupport"]
        ),
        .testTarget(
            name: "GroundControlAppTests",
            dependencies: [
                "GroundControlUI", "GroundControlModel", "LocalProtocol", "SystemSupport",
                "AgentCtlCore",
            ]
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: [
                "AgentDaemonCore", "AgentAdapters", "AgentCtlCore", "DemoLab", "GroundControlModel",
                "ActionPlanner", "NativeExecutor", "Persistence", "RuntimeObserver",
                "OwnershipGraph", "RuleEngine", "SystemSupport", "LocalProtocol", "GroundControlUI",
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
