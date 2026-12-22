// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Downloader",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Downloader", targets: ["Downloader"])],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../Sourcing"),
        .package(path: "../Packer"),
        .package(path: "../Library"),
        .package(path: "../Recognizer"),
        .package(path: "../Analysis"),
    ],
    targets: [
        .target(name: "Downloader", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "Sourcing", package: "Sourcing"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Library", package: "Library"),
            .product(name: "Recognizer", package: "Recognizer"),
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "AnalysisStore", package: "Analysis"),
        ]),
        .testTarget(name: "DownloaderTests", dependencies: [
            "Downloader",
            .product(name: "Core", package: "Core"),
            .product(name: "Sourcing", package: "Sourcing"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Library", package: "Library"),
            .product(name: "Recognizer", package: "Recognizer"),
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "AnalysisStore", package: "Analysis"),
        ]),
    ]
)
