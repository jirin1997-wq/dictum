// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Dictum",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", exact: "1.1.1"),
        // Vendored copy of FluidAudio v0.18.3 (speaker diarization), avoids a git clone at build time.
        .package(path: "Vendor/FluidAudio")
    ],
    targets: [
        // Catches Objective-C exceptions before they unwind through Swift code (see ObjCExceptions.h).
        .target(name: "ObjCExceptions", path: "Sources/ObjCExceptions"),
        .executableTarget(
            name: "Dictum",
            dependencies: [
                "ObjCExceptions",
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "FluidAudio", package: "FluidAudio")
            ],
            path: "Sources/Dictum",
            exclude: ["Info.plist"],
            resources: [.copy("Fonts")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                // Embed Info.plist so macOS shows permission prompts for the bare executable
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", "Sources/Dictum/Info.plist"])
            ]
        )
    ]
)
