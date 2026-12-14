// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FleetMonitor",
    platforms: [.macOS(.v26)],
    products: [.executable(name: "FleetMonitor", targets: ["FleetMonitor"])],
    targets: [
        .target(name: "FleetCore"),
        .executableTarget(name: "FleetMonitor", dependencies: ["FleetCore"]),
        .testTarget(name: "FleetCoreTests", dependencies: ["FleetCore"]),
    ]
)
