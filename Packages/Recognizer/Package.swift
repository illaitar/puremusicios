// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Recognizer",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Recognizer", targets: ["Recognizer"])],
    dependencies: [.package(path: "../Core")],
    targets: [
        .target(name: "Recognizer", dependencies: [.product(name: "Core", package: "Core")]),
        .testTarget(name: "RecognizerTests", dependencies: ["Recognizer", .product(name: "Core", package: "Core")],
                    resources: [.copy("Fixtures")]),
    ]
)
