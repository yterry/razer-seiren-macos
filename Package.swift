// swift-tools-version:6.0
// Tools-version 6.0 so the manifest links against the Command Line Tools'
// current PackageDescription initializer (CLT-only installs omit the older 5.x
// symbol). We use only universally-available Package parameters and keep the
// code clean under the Swift 6 language mode, so it builds on any 6.x toolchain.
import PackageDescription

let package = Package(
    name: "seiren-mac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "seiren-mac", targets: ["seiren-mac"]),
        .executable(name: "seiren-probe", targets: ["seiren-probe"]),
        .library(name: "SeirenKit", targets: ["SeirenKit"]),
    ],
    targets: [
        // Vendored RNNoise (xiph/rnnoise, BSD-3) — RT neural noise suppression
        // for the "Studio Denoise" mode. No build step: prebuilt C sources +
        // committed model weights (Sources/RNNoise/src/rnnoise_data.c). See
        // Sources/RNNoise/COPYING + NOTICE; model pinned in MODEL_VERSION.
        .target(
            name: "RNNoise",
            path: "Sources/RNNoise",
            sources: ["src"],
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                // The Intel slice of the universal release build uses RNNoise's
                // SSE2 code on purpose: AVX2 would need per-file flags SwiftPM
                // can't express, and SSE2 runs on every Intel Mac, including old
                // ones on a newer macOS through OpenCore Legacy Patcher. Silence
                // upstream's "only SSE2" notice and a 64-to-32 warning that only
                // multi-arch (Xcode build system) builds turn on, so release logs
                // stay clean without editing the vendored sources.
                .unsafeFlags(["-Wno-#warnings", "-Wno-shorten-64-to-32"]),
                // Optimize RNNoise in debug builds too: the vendored model is slow
                // without optimization, which its tests pay for on every `swift test`
                // run, and nobody steps through it in a debugger.
                .unsafeFlags(["-O2"], .when(configuration: .debug)),
            ]
        ),

        // Real-time-safe audio DSP in C (biquad EQ, noise gate, RNNoise glue +
        // lock-free coefficient handoff). C, not Swift, so the audio thread
        // never touches the Swift runtime. See Sources/SeirenDSP/include/SeirenDSP.h.
        .target(name: "SeirenDSP", dependencies: ["RNNoise"]),

        // Model-independent core: HID transport, device registry, controller,
        // monitor engine, EQ. No AppKit — keeps it testable and reusable.
        .target(name: "SeirenKit", dependencies: ["SeirenDSP"]),

        // The macOS menu-bar agent.
        .executableTarget(
            name: "seiren-mac",
            dependencies: ["SeirenKit"],
            // Exclude the plist from the source compile; it is embedded via the
            // linker flag below, not compiled.
            exclude: ["Info.plist", "Seiren.entitlements"],
            linkerSettings: [
                // Embed Info.plist into the Mach-O __TEXT,__info_plist section so
                // the *running binary* carries NSMicrophoneUsageDescription even
                // when launched unbundled via `swift run`. Without a reachable
                // usage string the AVCaptureDevice microphone prompt won't show.
                // The path is resolved relative to the package root at link time.
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Sources/seiren-mac/Info.plist",
                ])
            ]
        ),

        // CoreAudio diagnostic (control dump, monitor experiments) plus the
        // `lighting` subcommands, which drive SeirenKit's HID lighting path.
        .executableTarget(name: "seiren-probe", dependencies: ["SeirenKit"]),

        .testTarget(
            name: "SeirenKitTests",
            dependencies: ["SeirenKit", "SeirenDSP", "RNNoise"]
        ),
        .testTarget(name: "SeirenMacTests", dependencies: ["seiren-mac", "SeirenKit", "SeirenDSP"]),
    ]
)
