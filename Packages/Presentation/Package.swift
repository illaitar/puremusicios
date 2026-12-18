// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Presentation",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Presentation", targets: ["Presentation"])],
    dependencies: [.package(path: "../Core"), .package(path: "../Sourcing"), .package(path: "../Downloader"),
                   .package(path: "../Library"), .package(path: "../Recognizer"), .package(path: "../Shazam")],
    targets: [
        .target(name: "Presentation", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "Sourcing", package: "Sourcing"),
            .product(name: "Downloader", package: "Downloader"),
            .product(name: "Library", package: "Library"),
            .product(name: "Recognizer", package: "Recognizer"),
            .product(name: "Shazam", package: "Shazam"),
        ]),
        .testTarget(name: "PresentationTests", dependencies: [
            "Presentation",
            .product(name: "Core", package: "Core"),
            .product(name: "Sourcing", package: "Sourcing"),
            .product(name: "Downloader", package: "Downloader"),
            .product(name: "Library", package: "Library"),
            .product(name: "Recognizer", package: "Recognizer"),
            .product(name: "Shazam", package: "Shazam"),
        ]),
    ]
)
