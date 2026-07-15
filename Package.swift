// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AgentGroundControl",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GroundControlModel", targets: ["GroundControlModel"])
    ],
    targets: [
        .target(name: "GroundControlModel"),
        .testTarget(name: "GroundControlModelTests", dependencies: ["GroundControlModel"]),
    ],
    swiftLanguageModes: [.v6]
)
