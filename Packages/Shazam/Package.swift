// swift-tools-version: 6.4
import PackageDescription

/// Распознавание песни с микрофона (поток shazam): отпечаток в формате Shazam считается на телефоне, на сервер уходит
/// только он. Packer и Sourcing — только для живой проверки (`PLASTINKA_LIVE=1`): кусок трека тем же путём YouTube.
let package = Package(
    name: "Shazam",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Shazam", targets: ["Shazam"])],
    dependencies: [.package(path: "../Packer"), .package(path: "../Sourcing")],
    targets: [
        .target(name: "Shazam"),
        .testTarget(name: "ShazamTests", dependencies: [
            "Shazam",
            .product(name: "Packer", package: "Packer"),
            .product(name: "Sourcing", package: "Sourcing"),
        ], resources: [.copy("Fixtures")]),
    ]
)
