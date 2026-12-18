// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Repacker",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Repacker", targets: ["Repacker"])],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../Library"),
        .package(path: "../Packer"),
        .package(path: "../Separation"),
    ],
    targets: [
        .target(name: "Repacker", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Separation", package: "Separation"),
        ]),
        .testTarget(name: "RepackerTests", dependencies: [
            "Repacker",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Separation", package: "Separation"),
        ]),
    ]
)
