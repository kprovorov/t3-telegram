// swift-tools-version:5.9

import PackageDescription

let package = Package(
    name: "AgentsConnection",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "AgentsConnection", targets: ["AgentsConnection"]),
    ],
    dependencies: [
        .package(path: "../AgentsProtocol"),
        // For the check only: the library must not know the store.
        .package(path: "../AgentsStore"),
        // CryptoKit's API for Linux. Apple platforms, and so the app, use CryptoKit itself.
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.4.0"),
    ],
    targets: [
        .target(
            name: "AgentsConnection",
            dependencies: [
                "AgentsProtocol",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "Sources"
        ),
        .testTarget(
            name: "AgentsConnectionTests",
            dependencies: [
                "AgentsConnection",
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux])),
            ],
            path: "Tests"
        ),
        // Pairs with a real server and prints its live session list. See `Check/check.mjs`.
        .executableTarget(
            name: "agents-check",
            dependencies: ["AgentsConnection", "AgentsProtocol", "AgentsStore"],
            path: "Check/Sources"
        ),
    ]
)
