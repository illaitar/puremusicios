// swift-tools-version: 6.4
import PackageDescription

// План 17, часть 1: разделение трека на 4 стема (HTDemucs v4, Core ML). Без зависимостей: только системные
// Accelerate (STFT/ISTFT), Core ML (модель) и AVFoundation (декод и запись CAF).
let package = Package(
    name: "Separation",
    platforms: [.iOS("26.0"), .macOS("15.0")],
    products: [.library(name: "Separation", targets: ["Separation"])],
    targets: [
        .target(name: "Separation"),
        .testTarget(name: "SeparationTests", dependencies: ["Separation"],
                    resources: [.copy("Fixtures")]),
    ]
)
