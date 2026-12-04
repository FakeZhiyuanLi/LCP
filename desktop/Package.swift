// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LCPDesktop",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "LCPContextCore", targets: ["LCPContextCore"]),
        .library(name: "LCPContextServices", targets: ["LCPContextServices"]),
        .executable(name: "LCPDesktop", targets: ["LCPDesktop"]),
        .executable(name: "LCPAgentBridge", targets: ["LCPAgentBridge"]),
    ],
    dependencies: [
        .package(path: "../client"),
        // Over-the-air updates. Pinned to an exact release; Package.resolved records the
        // revision and Sparkle's manifest pins the binary artifact's checksum.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "LCPContextCore"),
        // Unmodified Argon2 reference implementation (tag 20190702); see Sources/CArgon2/README.md.
        .target(name: "CArgon2", exclude: ["LICENSE", "README.md"],
                cSettings: [.define("ARGON2_NO_THREADS"), .headerSearchPath(".")]),
        .target(name: "LCPContextServices", dependencies: ["LCPContextCore", "CArgon2"]),
        // MathJax (build 129) is a bundled script resource; see scripts/mathjax.
        .executableTarget(name: "LCPDesktop", dependencies: ["LCPContextCore", "LCPContextServices", .product(name: "LCPClient", package: "client"), .product(name: "Sparkle", package: "Sparkle")], resources: [.copy("Resources/MathJax")]),
        .executableTarget(name: "LCPAgentBridge", dependencies: ["LCPContextCore", "LCPContextServices"]),
        .testTarget(name: "LCPContextCoreTests", dependencies: ["LCPContextCore"]),
        .testTarget(name: "LCPContextServicesTests", dependencies: ["LCPContextCore", "LCPContextServices"]),
        .testTarget(name: "LCPAgentBridgeTests", dependencies: ["LCPContextCore", "LCPContextServices", "LCPAgentBridge"]),
        .testTarget(name: "LCPDesktopTests", dependencies: ["LCPDesktop", "LCPContextServices"]),
    ]
)
