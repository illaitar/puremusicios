// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Equalizer",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Equalizer", targets: ["Equalizer"])],
    dependencies: [
        .package(path: "../Core"), .package(path: "../Packer"),
        // Только для хост-теста EqualizerPlayerTests: сама цель Equalizer от Player не зависит.
        .package(path: "../Player"), .package(path: "../Library"),
    ],
    targets: [
        .target(name: "CEQ", linkerSettings: [
            .linkedFramework("Accelerate"), .linkedFramework("MediaToolbox"),
            .linkedFramework("CoreMedia"), .linkedFramework("AudioToolbox"),
        ]),
        .target(name: "Equalizer", dependencies: [
            "CEQ",
            .product(name: "Core", package: "Core"),
            .product(name: "Packer", package: "Packer"),
        ], resources: [.copy("Resources/AutoEQ")]),
        .testTarget(name: "CEQTests", dependencies: [
            "CEQ", "Equalizer", .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "EqualizerTests", dependencies: [
            "Equalizer", "CEQ",
            .product(name: "Core", package: "Core"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "EqualizerPlayerTests", dependencies: [
            "Equalizer", "CEQ",
            .product(name: "Core", package: "Core"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Player", package: "Player"),
            .product(name: "Library", package: "Library"),
        ]),
    ],
    cLanguageStandard: .gnu11
)
