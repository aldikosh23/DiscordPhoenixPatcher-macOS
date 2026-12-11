// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DiscordPhoenixPatcher",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "PhoenixPatcherCore",
            targets: ["PhoenixPatcherCore"]
        ),
        .executable(
            name: "phoenix-patcher",
            targets: ["PhoenixPatcherCLI"]
        ),
        .executable(
            name: "DiscordPhoenixPatcherApp",
            targets: ["DiscordPhoenixPatcherApp"]
        )
    ],
    targets: [
        .target(
            name: "PhoenixPatcherCore",
            path: "Sources/PhoenixPatcherCore"
        ),
        .executableTarget(
            name: "PhoenixPatcherCLI",
            dependencies: ["PhoenixPatcherCore"],
            path: "Sources/PhoenixPatcherCLI"
        ),
        .executableTarget(
            name: "DiscordPhoenixPatcherApp",
            dependencies: ["PhoenixPatcherCore"],
            path: "Sources/DiscordPhoenixPatcherApp"
        ),
        .testTarget(
            name: "PhoenixPatcherCoreTests",
            dependencies: ["PhoenixPatcherCore"],
            path: "Tests/PhoenixPatcherCoreTests"
        )
    ]
)
