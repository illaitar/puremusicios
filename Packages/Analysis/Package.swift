// swift-tools-version: 6.4
import PackageDescription

/// Анализ трека (спека миксапов §3.1): свой DSP на C (`CAnalysis`), модель и кодек (`Analysis`, без GRDB),
/// хранение в библиотеке, анализ по требованию и фоновый догон (`AnalysisStore`).
let package = Package(
    name: "Analysis",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [
        .library(name: "Analysis", targets: ["Analysis"]),
        .library(name: "AnalysisStore", targets: ["AnalysisStore"]),
    ],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../Packer"),
        .package(path: "../Library"),
    ],
    targets: [
        .target(name: "CAnalysis", linkerSettings: [.linkedFramework("Accelerate")]),
        .target(name: "Analysis", dependencies: [
            "CAnalysis",
            .product(name: "Core", package: "Core"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .target(name: "AnalysisStore", dependencies: [
            "Analysis",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "AnalysisStoreTests", dependencies: [
            "AnalysisStore", "Analysis",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
        ]),
        .testTarget(name: "AnalysisTests", dependencies: [
            "Analysis", "CAnalysis",
            .product(name: "Packer", package: "Packer"),
        ]),
    ],
    cLanguageStandard: .gnu11
)
