// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Player",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Player", targets: ["Player"])],
    dependencies: [.package(path: "../Core"), .package(path: "../Library"), .package(path: "../Packer")],
    targets: [
        // Узел движка сохранённых треков (план 10b): AUv3-эффект в процессе и RT-рендер на C.
        .target(name: "CPlayer", linkerSettings: [
            .linkedFramework("AudioToolbox"), .linkedFramework("AVFoundation"),
        ]),
        .target(name: "Player", dependencies: [
            "CPlayer",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "PlayerTests", dependencies: [
            "Player", "CPlayer",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
        ]),
    ],
    cLanguageStandard: .gnu11
)
