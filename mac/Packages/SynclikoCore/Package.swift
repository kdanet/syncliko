// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SynclikoCore",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "SynclikoProtocol", targets: ["SynclikoProtocol"]),
        .library(name: "SynclikoTransport", targets: ["SynclikoTransport"]),
        .library(name: "SynclikoNetwork", targets: ["SynclikoNetwork"]),
        .library(name: "SynclikoLocal", targets: ["SynclikoLocal"]),
        .executable(name: "syncliko", targets: ["SynclikoCommand"]),
        .executable(name: "syncliko-probe", targets: ["syncliko-probe"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.0.0"),
    ],
    targets: [
        .target(name: "SynclikoProtocol"),
        .target(
            name: "SynclikoTransport",
            dependencies: [
                "SynclikoProtocol",
                .product(name: "X509", package: "swift-certificates"),
            ]
        ),
        .target(
            name: "SynclikoNetwork",
            dependencies: [
                "SynclikoProtocol",
                .product(name: "X509", package: "swift-certificates"),
            ]
        ),
        .target(name: "SynclikoLocal"),
        // The command line. The app's project builds it, too, for Contents/Helpers. The module can't be called like the program: on most Macs
        // "syncliko" and "Syncliko", the app's, are the same file name.
        .executableTarget(name: "SynclikoCommand", dependencies: ["SynclikoLocal"]),
        .executableTarget(
            name: "syncliko-probe",
            dependencies: ["SynclikoProtocol", "SynclikoTransport"]
        ),
        .testTarget(name: "SynclikoProtocolTests", dependencies: ["SynclikoProtocol"]),
        .testTarget(name: "SynclikoTransportTests", dependencies: ["SynclikoTransport", "SynclikoProtocol", "SynclikoNetwork"]),
        // With the program: some tests run it against linux/target/debug/syncliko and against the app.
        .testTarget(name: "SynclikoNetworkTests", dependencies: ["SynclikoNetwork", "SynclikoCommand", "SynclikoProtocol", "SynclikoTransport"]),
        .testTarget(name: "SynclikoLocalTests", dependencies: ["SynclikoLocal", "SynclikoCommand"]),
    ]
)
