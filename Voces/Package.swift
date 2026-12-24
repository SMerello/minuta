// swift-tools-version: 6.2
import PackageDescription

// Va aparte de Minuta: procesar.py lo llama como a whisper-cli y, al terminar, devuelve toda la memoria.
// Si falla, la reunión sigue igual, sin separar las voces.
let package = Package(
    name: "minuta-voces",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Solo la parte que separa voces ("Diarizer"), sin la de texto a voz.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["Diarizer"]),
    ],
    targets: [
        .executableTarget(
            name: "minuta-voces",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
