// swift-tools-version: 6.4
import PackageDescription

/// «Живая обложка» (план 11): сигнал → поза обложки. Сетка долей и энергия из `TrackAnalysis`, бас (огибающая 30–150 Гц
/// и удары, `BassFollower`) из живых уровней (измеритель движка, лента эквалайзера), стили, «Уменьшение движения»,
/// вспышки не чаще 3 в секунду.
/// Чистая логика без UI и аудио: вид и источники — в приложении.
let package = Package(
    name: "LiveCover",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "LiveCover", targets: ["LiveCover"])],
    dependencies: [
        .package(path: "../Analysis"),
        .package(path: "../Settings"),
        // Только для сквозного теста баса (`BassEndToEndTests`: настоящий C-измеритель движка → `BassFollower`):
        // сама цель LiveCover от Player не зависит.
        .package(path: "../Player"),
    ],
    targets: [
        .target(name: "LiveCover", dependencies: [
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "Settings", package: "Settings"),
        ]),
        .testTarget(name: "LiveCoverTests", dependencies: [
            "LiveCover",
            .product(name: "Analysis", package: "Analysis"),
            .product(name: "Settings", package: "Settings"),
            .product(name: "Player", package: "Player"),
        ]),
    ]
)
