// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "RelaySecurity",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "RelaySecurity", targets: ["RelaySecurity"]),
               .executable(name: "RelayCryptoProbe", targets: ["RelayCryptoProbe"]),
               .executable(name: "MacKeychainBridge", targets: ["MacKeychainBridge"]),
               .executable(name: "MacSyntheticWorker", targets: ["MacSyntheticWorker"]),
               .executable(name: "MacWorkerBoundaryProbe", targets: ["MacWorkerBoundaryProbe"])],
    targets: [.target(name: "RelaySecurity"),
              .executableTarget(name: "RelayCryptoProbe", dependencies: ["RelaySecurity"]),
              .executableTarget(name: "MacKeychainBridge", dependencies: ["RelaySecurity"]),
              .executableTarget(name: "MacSyntheticWorker", dependencies: ["RelaySecurity"]),
              .executableTarget(name: "MacWorkerBoundaryProbe", dependencies: ["RelaySecurity"]),
              .testTarget(name: "RelaySecurityTests", dependencies: ["RelaySecurity"])])
