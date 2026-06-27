// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "OpenWords",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "openwords", targets: ["openwords"]),
        .executable(name: "OpenWordsDesktop", targets: ["OpenWordsDesktop"]),
        .library(name: "OpenWordsCore", targets: ["OpenWordsCore"]),
        .library(name: "OpenWordsRuntime", targets: ["OpenWordsRuntime"])
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.12.4")
    ],
    targets: [
        .target(name: "OpenWordsCore"),
        .target(
            name: "OpenWordsRuntime",
            dependencies: [
                "OpenWordsCore",
                .product(name: "FluidAudio", package: "FluidAudio")
            ]
        ),
        .executableTarget(
            name: "openwords",
            dependencies: [
                "OpenWordsRuntime"
            ]
        ),
        .executableTarget(
            name: "openwords-tests",
            dependencies: ["OpenWordsCore"]
        ),
        .executableTarget(
            name: "OpenWordsDesktop",
            dependencies: ["OpenWordsRuntime"]
        )
    ]
)
