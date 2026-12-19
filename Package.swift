// swift-tools-version: 6.3

import PackageDescription

// The Clawprint service: runs on the local host in Docker, keeps the printer's MQTT connection,
// tracks events and inventory with BambuKit, and serves the iOS app.
let package = Package(
    name: "ClawprintServer",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "clawprint-server", targets: ["clawprint-server"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mthole/BambuKit.git", revision: "4c98e707c691aa2624077cec2a67e9794d9b417c"),
        .package(url: "https://github.com/swift-server-community/mqtt-nio.git", from: "2.12.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.29.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.24.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.10.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.5.0"),
    ],
    targets: [
        .target(
            name: "ClawprintService",
            dependencies: [
                "BambuKit",
                .product(name: "MQTTNIO", package: "mqtt-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "Hummingbird", package: "hummingbird"),
            ],
            resources: [.copy("PrinterRoots.pem")]
        ),
        .executableTarget(
            name: "clawprint-server",
            dependencies: ["ClawprintService", .product(name: "Hummingbird", package: "hummingbird"),
                           .product(name: "HummingbirdCore", package: "hummingbird"), .product(name: "HummingbirdTLS", package: "hummingbird"),
                           .product(name: "NIOSSL", package: "swift-nio-ssl")]
        ),
        .testTarget(
            name: "ClawprintServiceTests",
            dependencies: [
                "ClawprintService",
                .product(name: "HummingbirdTesting", package: "hummingbird"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
