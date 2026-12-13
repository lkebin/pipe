// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MuxCore",
    platforms: [.iOS(.v17), .macOS("15.0")],
    products: [
        .library(name: "MuxCore", targets: ["MuxCore"]),
        .library(name: "CitadelTransport", targets: ["CitadelTransport"]),
        .library(name: "MuxTerminal", targets: ["MuxTerminal"]),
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
        // Official libghostty-vt prebuilt (macOS + iOS + iOS simulator, headers + modulemap).
        // Checksum from https://release.files.ghostty.org/libghostty-vt/1.1.0/SHA256SUMS
        .binaryTarget(
            name: "CGhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.1.0/ghostty-vt-1.1.0.xcframework.zip",
            checksum: "b5f38b438b152a9814ecb17b97b8303e61a56533613034f4486af4395def236a"
        ),
        .target(name: "MuxTerminal", dependencies: ["CGhosttyVt"]),
        .testTarget(name: "MuxTerminalTests", dependencies: ["MuxTerminal"]),
    ]
)