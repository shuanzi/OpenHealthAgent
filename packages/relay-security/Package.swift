// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "RelaySecurity",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "RelaySecurity", targets: ["RelaySecurity"]),
               .executable(name: "RelayCryptoProbe", targets: ["RelayCryptoProbe"])],
    targets: [.target(name: "RelaySecurity"),
              .executableTarget(name: "RelayCryptoProbe", dependencies: ["RelaySecurity"]),
              .testTarget(name: "RelaySecurityTests", dependencies: ["RelaySecurity"])])
