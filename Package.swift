// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Learn",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Runs the Kokoro voice on this Mac.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["TTS", "NemoTextProcessing"]),
        // The terminal pane that runs Claude Code.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0"),
    ],
    targets: [
        .target(name: "LearnCore", dependencies: [.product(name: "FluidAudio", package: "FluidAudio"),
                                                .product(name: "SwiftTerm", package: "SwiftTerm")]),
        .executableTarget(name: "Learn", dependencies: ["LearnCore"]),
        // Headless checks: `swift run selfcheck logic`
        .executableTarget(name: "selfcheck", dependencies: ["LearnCore"]),
    ],
    swiftLanguageModes: [.v5]
)
