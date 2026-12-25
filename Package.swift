// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ClashPulse",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "ClashPulseCore",
            targets: ["ClashPulseCore"]
        ),
        .executable(
            name: "ClashPulseApp",
            targets: ["ClashPulseApp"]
        )
    ],
    targets: [
        .target(
            name: "ClashPulseCore",
            path: "Sources/ClashPulseCore"
        ),
        .executableTarget(
            name: "ClashPulseApp",
            dependencies: ["ClashPulseCore"],
            path: "Sources/ClashPulseApp"
        ),
        .testTarget(
            name: "ClashPulseCoreTests",
            dependencies: ["ClashPulseCore"],
            path: "Tests/ClashPulseCoreTests"
        ),
        .testTarget(
            name: "ClashPulseAppTests",
            dependencies: ["ClashPulseApp", "ClashPulseCore"],
            path: "Tests/ClashPulseAppTests"
        )
    ]
)
