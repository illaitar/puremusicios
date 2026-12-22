// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Sourcing",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Sourcing", targets: ["Sourcing"])],
    dependencies: [
        .package(path: "../Core"),
        .package(url: "https://github.com/alexeichhorn/YouTubeKit", exact: "0.4.12"),
    ],
    targets: [
        .target(name: "Sourcing", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "YouTubeKit", package: "YouTubeKit"),
        ]),
        .testTarget(name: "SourcingTests", dependencies: ["Sourcing", .product(name: "Core", package: "Core")],
                    resources: [.copy("Fixtures")]),
    ]
)
