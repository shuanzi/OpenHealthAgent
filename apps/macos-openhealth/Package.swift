// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenHealthMac",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "OpenHealthMacCore", targets: ["OpenHealthMacCore"]),
        .executable(name: "OpenHealthMac", targets: ["OpenHealthMac"])
    ],
    targets: [
        .target(name: "OpenHealthMacCore"),
        .executableTarget(name: "OpenHealthMac", dependencies: ["OpenHealthMacCore"]),
        .testTarget(name: "OpenHealthMacTests", dependencies: ["OpenHealthMacCore"], resources: [.process("Fixtures")])
    ]
)
