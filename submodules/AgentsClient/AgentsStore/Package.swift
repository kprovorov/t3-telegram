// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "AgentsStore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "AgentsStore", targets: ["AgentsStore"]),
    ],
    dependencies: [
        .package(path: "../AgentsProtocol"),
    ],
    targets: [
        .target(name: "AgentsStore", dependencies: ["AgentsProtocol"], path: "Sources"),
        .testTarget(name: "AgentsStoreTests", dependencies: ["AgentsStore", "AgentsProtocol"], path: "Tests"),
    ]
)
