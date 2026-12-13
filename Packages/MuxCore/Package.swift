// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MuxCore",
    platforms: [.iOS(.v17), .macOS("15.0")],
    products: [
        .library(name: "MuxCore", targets: ["MuxCore"]),
        .library(name: "CitadelTransport", targets: ["CitadelTransport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel", .upToNextMinor(from: "0.12.1")),
    ],
    targets: [
        .target(name: "MuxCore"),
        .testTarget(name: "MuxCoreTests", dependencies: ["MuxCore"], resources: [.copy("Fixtures")]),
        .target(name: "CitadelTransport", dependencies: [
            "MuxCore",
            .product(name: "Citadel", package: "Citadel"),
        ]),
        .testTarget(name: "CitadelTransportTests", dependencies: ["CitadelTransport", "MuxCore"]),
    ]
)