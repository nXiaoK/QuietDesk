// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AssistHostExample",
    platforms: [.macOS(.v14)],
    dependencies: [.package(name: "QuietDesk", path: "../..")],
    targets: [
        .executableTarget(
            name: "assist-host",
            dependencies: [.product(name: "QuietDeskAssistSDK", package: "QuietDesk")],
            path: ".",
            exclude: ["Package.swift"],
            sources: ["HostExample.swift"]
        )
    ]
)
