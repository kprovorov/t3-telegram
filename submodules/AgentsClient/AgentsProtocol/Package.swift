// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "AgentsProtocol",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "AgentsProtocol", targets: ["AgentsProtocol"]),
    ],
    targets: [
        .target(name: "AgentsProtocol", path: "Sources"),
        // The tests read the fixtures from the source tree, as they do under Bazel.
        .testTarget(name: "AgentsProtocolTests", dependencies: ["AgentsProtocol"], path: "Tests", exclude: ["Fixtures"]),
    ]
)
