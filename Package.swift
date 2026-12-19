// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GameConsole",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "GameConsoleCore",
            path: "Sources/GameConsoleCore"
        ),
        .executableTarget(
            name: "GameConsole",
            dependencies: ["GameConsoleCore"],
            path: "Sources/GameConsole"
        ),
        .testTarget(
            name: "GameConsoleTests",
            dependencies: ["GameConsoleCore"],
            path: "Tests/GameConsoleTests"
        )
    ]
)
