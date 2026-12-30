// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "QuietDesk",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "QuietDeskAssistSDK", targets: ["QuietDeskAssistSDK"]),
        .library(name: "QuietDeskCore", targets: ["QuietDeskCore"]),
        .executable(name: "QuietDesk", targets: ["QuietDesk"]),
        .executable(name: "QuietDeskChecks", targets: ["QuietDeskChecks"]),
        .executable(name: "QuietDeskUpdateTool", targets: ["QuietDeskUpdateTool"])
    ],
    targets: [
        .target(name: "QuietDeskAssistSDK"),
        .target(name: "QuietDeskCore", resources: [.process("Localization")], swiftSettings: [.enableUpcomingFeature("StrictConcurrency")]),
        .executableTarget(name: "QuietDesk", dependencies: ["QuietDeskCore"]),
        .executableTarget(name: "QuietDeskChecks", dependencies: ["QuietDeskCore"], path: "Checks"),
        .executableTarget(name: "QuietDeskUpdateTool", dependencies: ["QuietDeskCore"])
    ]
)
