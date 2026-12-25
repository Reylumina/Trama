// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TramaCore",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
    ],
    products: [
        .library(name: "CoreTextKit", targets: ["CoreTextKit"]),
        .library(name: "CoreModelKit", targets: ["CoreModelKit"]),
        .library(name: "CoreContextKit", targets: ["CoreContextKit"]),
    ],
    targets: [
        .target(
            name: "CoreTextKit",
            dependencies: []
        ),
        .target(
            name: "CoreModelKit",
            dependencies: ["CoreTextKit"]
        ),
        .target(
            name: "CoreContextKit",
            dependencies: ["CoreTextKit", "CoreModelKit"]
        ),
        .testTarget(
            name: "TramaCoreTests",
            dependencies: ["CoreTextKit", "CoreModelKit", "CoreContextKit"]
        ),
    ]
)
