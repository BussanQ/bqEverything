// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "EverythingMac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "EverythingMac", targets: ["EverythingMac"]),
        .library(name: "EverythingMacCore", targets: ["EverythingMacCore"])
    ],
    targets: [
        .executableTarget(name: "EverythingMac", dependencies: ["EverythingMacCore"]),
        .target(name: "EverythingMacCore", linkerSettings: [
            .linkedLibrary("compression"), .linkedFramework("CoreServices")
        ]),
        .testTarget(name: "EverythingMacTests", dependencies: ["EverythingMacCore"])
    ]
)
