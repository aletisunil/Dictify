// swift-tools-version: 6.2
import PackageDescription

// Dictify's on-device speech recognition. A thin layer over FluidAudio's
// CoreML port of NVIDIA Parakeet TDT, kept in its own package so the app sees
// a small API and FluidAudio's optional subsystems stay out of the app:
// `traits: []` turns off its TTS, speaker diarization and the prebuilt NeMo
// text-normalization binary, none of which batch transcription uses.
let package = Package(
    name: "LocalASR",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LocalASR", targets: ["LocalASR"]),
        // Transcribes a WAV file with a downloaded model from the command
        // line. Used by the E2E scripts to check the models outside the app.
        .executable(name: "localasr-probe", targets: ["LocalASRProbe"]),
    ],
    dependencies: [
        // Pinned: model folder layout and the download API have changed
        // between minor releases. Bump deliberately and re-run the E2E check.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.6", traits: [])
    ],
    targets: [
        .target(
            name: "LocalASR",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .executableTarget(
            name: "LocalASRProbe",
            dependencies: ["LocalASR"]
        ),
    ]
)
