// swift-tools-version: 6.4
import PackageDescription

let swiftSettings: [SwiftSetting] = [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]

let package = Package(
    name: "SpeechKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "SpeechKit",
            targets: ["SpeechKit"]
        ),
        .library(name: "DictationLibrary", targets: ["DictationLibrary"]),
        .library(name: "SpeakerRecognition", targets: ["SpeakerRecognition"]),
        .library(name: "VoiceLibrary", targets: ["VoiceLibrary"]),
        .library(name: "SpeechDetection", targets: ["SpeechDetection"]),
        .library(name: "VoicePrints", targets: ["VoicePrints"]),
        .executable(name: "speechkit", targets: ["SpeechKitCommand"])
    ],
    targets: [
        .executableTarget(name: "SpeechKitCommand", dependencies: ["SpeechKit", "SpeechDetection"], path: "SpeechKitCommand/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "SpeechKitCommandTests", dependencies: ["SpeechKitCommand"], path: "SpeechKitCommand/Tests", swiftSettings: swiftSettings),
        .target(name: "SpeechDetection", path: "SpeechDetection/Sources", resources: [.copy("Resources/SileroVAD.weights"), .copy("Resources/NOTICE.md")], swiftSettings: swiftSettings),
        .testTarget(name: "SpeechDetectionTests", dependencies: ["SpeechDetection"], path: "SpeechDetection/Tests", resources: [.process("Fixtures")], swiftSettings: swiftSettings),
        .target(name: "SpeakerRecognition", dependencies: ["SpeechKit", "VoicePrints"], path: "SpeakerRecognition/Sources", resources: [.copy("Resources/SpeakerModel.mlmodelc"), .copy("Resources/Apache-2.0.txt"), .copy("Resources/NOTICE.md")], swiftSettings: swiftSettings),
        .target(name: "VoicePrints", path: "VoicePrints/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "VoicePrintsTests", dependencies: ["VoicePrints"], path: "VoicePrints/Tests", swiftSettings: swiftSettings),
        .testTarget(name: "SpeakerRecognitionTests", dependencies: ["SpeakerRecognition"], path: "SpeakerRecognition/Tests", resources: [.process("Fixtures")], swiftSettings: swiftSettings),
        .target(name: "VoiceLibrary", dependencies: ["DictationLibrary", "SpeakerRecognition"], path: "VoiceLibrary/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "VoiceLibraryTests", dependencies: ["VoiceLibrary", "VoicePrints"], path: "VoiceLibrary/Tests", swiftSettings: swiftSettings),
        .target(name: "DictationLibrary", dependencies: ["SpeechKit"], path: "DictationLibrary/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "DictationLibraryTests", dependencies: ["DictationLibrary"], path: "DictationLibrary/Tests", swiftSettings: swiftSettings),
        .target(
            name: "SpeechKit",
            path: "SpeechKit/Sources",
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SpeechKitTests",
            dependencies: ["SpeechKit"],
            path: "SpeechKit/Tests",
            resources: [
                .process("Transcription/Fixtures")
            ],
            swiftSettings: swiftSettings
        )
    ]
)
