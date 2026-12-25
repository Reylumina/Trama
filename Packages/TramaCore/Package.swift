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
        .library(name: "CoreLLMKit", targets: ["CoreLLMKit"]),
        .library(name: "CoreRecallKit", targets: ["CoreRecallKit"]),
        .library(name: "CoreNarrativeKit", targets: ["CoreNarrativeKit"]),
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
        .target(
            name: "CoreLLMKit",
            dependencies: ["CoreTextKit", "CoreModelKit", "CoreContextKit"]
        ),
        .target(
            name: "CoreRecallKit",
            dependencies: ["CoreTextKit", "CoreModelKit", "CoreContextKit", "CoreLLMKit"]
        ),
        .target(
            name: "CoreNarrativeKit",
            dependencies: ["CoreTextKit", "CoreModelKit", "CoreContextKit", "CoreLLMKit"]
        ),
        .testTarget(
            name: "TramaCoreTests",
            dependencies: [
                "CoreTextKit",
                "CoreModelKit",
                "CoreContextKit",
                "CoreLLMKit",
                "CoreRecallKit",
                "CoreNarrativeKit",
            ]
        ),
    ]
)
