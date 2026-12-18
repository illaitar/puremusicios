// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Packer",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Packer", targets: ["Packer"])],
    dependencies: [.package(path: "../Core")],
    targets: [
        .target(name: "Packer", dependencies: [.product(name: "Core", package: "Core")]),
        .testTarget(
            name: "PackerTests",
            dependencies: ["Packer", .product(name: "Core", package: "Core")],
            resources: [.copy("Fixtures")]
        ),
    ]
)
