// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "MuxCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "MuxCore", targets: ["MuxCore"]),
    ],
    targets: [
        .target(name: "MuxCore"),
        .testTarget(name: "MuxCoreTests", dependencies: ["MuxCore"], resources: [.copy("Fixtures")]),
    ]
)