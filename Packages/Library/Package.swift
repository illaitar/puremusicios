// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Library",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Library", targets: ["Library"])],
    dependencies: [
        .package(path: "../Core"),
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
    ],
    targets: [
        .target(name: "Library", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
        .testTarget(name: "LibraryTests", dependencies: [
            "Library",
            .product(name: "Core", package: "Core"),
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
    ]
)
