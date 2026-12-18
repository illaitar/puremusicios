// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "Settings",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Settings", targets: ["Settings"])],
    targets: [
        .target(name: "Settings"),
        .testTarget(name: "SettingsTests", dependencies: ["Settings"]),
    ]
)
