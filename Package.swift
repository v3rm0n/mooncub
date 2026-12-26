// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Mooncub",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "MooncubCore", targets: ["MooncubCore"]),
        .executable(name: "Mooncub", targets: ["Mooncub"]),
        .executable(name: "ViewerWatchdog", targets: ["ViewerWatchdog"]),
    ],
    targets: [
        .target(
            name: "MooncubCore",
            path: "Sources/MooncubCore"
        ),
        .executableTarget(
            name: "Mooncub",
            dependencies: ["MooncubCore"],
            path: "Sources/Mooncub"
        ),
        .executableTarget(
            name: "ViewerWatchdog",
            path: "Sources/ViewerWatchdog"
        ),
        .testTarget(
            name: "MooncubTests",
            dependencies: ["MooncubCore"],
            path: "Tests/MooncubTests"
        ),
    ]
)
