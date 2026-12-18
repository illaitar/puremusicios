// swift-tools-version: 6.4
import PackageDescription

/// Миксапы (спека миксапов §3.1): раскладка проекта по тактам, подготовка клипов (стемы → растяжение
/// `AVAudioUnitTimePitch`), сведение дорожек с переходами и мастер-лимитером, превью на своём движке,
/// рендер в библиотеку, подсказки «что дальше».
let package = Package(
    name: "Mashup",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Mashup", targets: ["Mashup"])],
    dependencies: [
        .package(path: "../Core"),
        .package(path: "../Library"),
        .package(path: "../Packer"),
        .package(path: "../Analysis"),
        .package(path: "../Separation"),
        .package(path: "../Recognizer"),
    ],
    targets: [
        .target(name: "Mashup", dependencies: [
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "AnalysisStore", package: "Analysis"),
            .product(name: "Separation", package: "Separation"),
            .product(name: "Recognizer", package: "Recognizer"),
        ]),
        .testTarget(name: "MashupTests", dependencies: [
            "Mashup",
            .product(name: "Core", package: "Core"),
            .product(name: "Library", package: "Library"),
            .product(name: "Packer", package: "Packer"),
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "AnalysisStore", package: "Analysis"),
            .product(name: "Separation", package: "Separation"),
            .product(name: "Recognizer", package: "Recognizer"),
        ]),
    ]
)
