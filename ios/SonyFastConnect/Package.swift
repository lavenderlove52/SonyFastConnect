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
        )
    ],
    targets: [
        .target(
            name: "SonyProtocolCore",
            path: "Sources/SonyProtocolCore"
        )
    ]
)
