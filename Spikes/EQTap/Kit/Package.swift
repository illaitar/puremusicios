// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "EQTapKit",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "EQTapKit", targets: ["EQTapKit"])],
    dependencies: [.package(path: "../../../Packages/Core"), .package(path: "../../../Packages/Packer")],
    targets: [
        .target(name: "CSpike", linkerSettings: [
            .linkedFramework("MediaToolbox"), .linkedFramework("CoreMedia"),
            .linkedFramework("Accelerate"), .linkedFramework("AudioToolbox"),
        ]),
        .target(name: "EQTapKit", dependencies: [
            "CSpike",
            .product(name: "Core", package: "Core"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "EQTapMacTests", dependencies: ["EQTapKit", "CSpike"]),
    ],
    cLanguageStandard: .gnu11
)
