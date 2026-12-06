// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Clancy",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "Clancy", targets: ["Clancy"]),
        .executable(name: "aw-watcher-clancy", targets: ["AWWatcherClancy"]),
    ],
    targets: [
        .executableTarget(name: "Clancy", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "AWWatcherClancy", linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "ClancyTests", dependencies: ["Clancy"]),
    ]
)
