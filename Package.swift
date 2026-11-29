// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Recorder",
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "0.9.0"),
    ],
    targets: [
        .executableTarget(
            name: "Recorder",
            dependencies: [
                .product(name: "WhisperKit", package: "WhisperKit"),
                .product(name: "SpeakerKit", package: "WhisperKit"),
            ],
            path: "Sources/Recorder"
        ),
    ]
)
