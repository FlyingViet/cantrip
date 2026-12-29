// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "VoiceBench", platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/AtomGradient/swift-qwen3-tts", revision: "27a5b5b2c5d55258bead2c6e851208987e1ca225"),
        .package(url: "https://github.com/FluidInference/FluidAudio", revision: "c79c4106b954f81205113c3343e5a7e59a1089b5"),
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.29.1"),
    ],
    targets: [.executableTarget(name: "VoiceBench", dependencies: [
        .product(name: "Qwen3TTS", package: "swift-qwen3-tts"),
        .product(name: "FluidAudio", package: "FluidAudio"),
        .product(name: "MLX", package: "mlx-swift")],
        swiftSettings: [.swiftLanguageMode(.v5)])]
)
