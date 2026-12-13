// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MuxTestServer",
    platforms: [.macOS("15.0")],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel", .upToNextMinor(from: "0.12.1")),
    ],
    targets: [
        .executableTarget(name: "MuxTestServer", dependencies: [
            .product(name: "Citadel", package: "Citadel"),
        ]),
    ]
)