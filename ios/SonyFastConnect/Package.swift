// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SonyFastConnect",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "SonyProtocolCore",
            targets: ["SonyProtocolCore"]
        ),
        .library(
            name: "SonyFastConnectApp",
            targets: ["SonyFastConnectApp"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libssh2-spm.git", from: "2.0.3")
    ],
    targets: [
        .target(
            name: "SonyProtocolCore",
            dependencies: [
                .product(name: "CSSH2", package: "libssh2-spm")
            ],
            path: "Sources/SonyProtocolCore"
        ),
        .target(
            name: "SonyFastConnectApp",
            dependencies: ["SonyProtocolCore"],
            path: "Sources/SonyFastConnectApp"
        ),
        .testTarget(
            name: "SonyProtocolCoreTests",
            dependencies: ["SonyProtocolCore"],
            path: "Tests/SonyProtocolCoreTests"
        )
    ]
)
