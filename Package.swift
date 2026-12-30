// swift-tools-version: 6.4
import PackageDescription

let swiftSettings: [SwiftSetting] = [.enableUpcomingFeature("NonisolatedNonsendingByDefault")]

#if os(Linux)
let networking: (packages: [Package.Dependency], products: [Target.Dependency]) = (
    [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.39.1")
    ],
    [
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOWebSocket", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl")
    ]
)
let excludedSources = [
    "Shared/Networking/SpeechUploadMetrics.swift",
    "Shared/Networking/SpeechUploadWatchdog.swift",
    "Shared/Networking/StreamingHTTPBody.swift",
    "Shared/Networking/StreamingHTTPUpload.swift",
    "Transcription/Core/PCM16AudioEncoder.swift",
    "Transcription/Core/PCM16FLACFile.swift",
    "Transcription/Core/ProgressiveRealtimeTranscriptionSession.swift",
    "Transcription/Core/ProgressiveTranscriptionSession.swift",
    "Transcription/Core/RealtimeWebSocketTask.swift",
    "Transcription/Providers/Azure/AzureSpeechProgressiveTranscription.swift",
    "Transcription/Providers/Azure/AzureSpeechUploadObserver.swift",
    "Transcription/Recording"
]
let excludedTests = [
    "AppendBenchmarkTests.swift",
    "Shared/FixtureAudio.swift",
    "Shared/IntegrationAccess.swift",
    "Shared/ProviderHTTPTests.swift",
    "Shared/ProviderRelayTests.swift",
    "Transcription/AzureSpeechIntegrationTests.swift",
    "Transcription/DictationRecordingIntegrationTests.swift",
    "Transcription/DictationRecordingStoreTests.swift",
    "Transcription/DictationRetryScheduleTests.swift",
    "Transcription/GeminiTranscribeTests.swift",
    "Transcription/PCM16FLACFileTests.swift",
    "Transcription/ProgressiveRealtimeTranscriptionSessionTests.swift",
    "Transcription/ProviderLanguageTests.swift",
    "Transcription/RealtimeTranscriptionIntegrationTests.swift",
    "Transcription/StreamingHTTPBodyTests.swift",
    "Transcription/StreamingHTTPUploadTests.swift",
    "Transcription/TimedTranscriptTests.swift",
    "Transcription/TranscriptionIntegrationTests.swift"
]
let appleOnlyProducts: [Product] = []
let appleOnlyTargets: [Target] = []
#else
let networking: (packages: [Package.Dependency], products: [Target.Dependency]) = ([], [])
let excludedSources = ["Shared/Linux"]
let excludedTests: [String] = []
let appleOnlyProducts: [Product] = [
    .library(name: "DictationLibrary", targets: ["DictationLibrary"]),
    .library(name: "SpeakerRecognition", targets: ["SpeakerRecognition"]),
    .library(name: "VoiceLibrary", targets: ["VoiceLibrary"])
]
let appleOnlyTargets: [Target] = [
    .target(name: "SpeakerRecognition", dependencies: ["SpeechKit", "VoicePrints"], path: "SpeakerRecognition/Sources", resources: [.copy("Resources/SpeakerModel.mlmodelc"), .copy("Resources/Apache-2.0.txt"), .copy("Resources/NOTICE.md")], swiftSettings: swiftSettings),
    .testTarget(name: "SpeakerRecognitionTests", dependencies: ["SpeakerRecognition"], path: "SpeakerRecognition/Tests", resources: [.process("Fixtures")], swiftSettings: swiftSettings),
    .target(name: "DictationLibrary", dependencies: ["SpeechKit"], path: "DictationLibrary/Sources", swiftSettings: swiftSettings),
    .testTarget(name: "DictationLibraryTests", dependencies: ["DictationLibrary"], path: "DictationLibrary/Tests", swiftSettings: swiftSettings),
    .target(name: "VoiceLibrary", dependencies: ["DictationLibrary", "SpeakerRecognition"], path: "VoiceLibrary/Sources", swiftSettings: swiftSettings),
    .testTarget(name: "VoiceLibraryTests", dependencies: ["VoiceLibrary", "VoicePrints"], path: "VoiceLibrary/Tests", swiftSettings: swiftSettings)
]
#endif

let package = Package(
    name: "SpeechKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26)
    ],
    products: [
        .library(name: "SpeechKit", targets: ["SpeechKit"]),
        .library(name: "SpeechDetection", targets: ["SpeechDetection"]),
        .library(name: "VoicePrints", targets: ["VoicePrints"]),
        .library(name: "SpeakerSeparation", targets: ["SpeakerSeparation"]),
        .executable(name: "speechkit", targets: ["SpeechKitCommand"])
    ] + appleOnlyProducts,
    dependencies: networking.packages,
    targets: [
        .executableTarget(name: "SpeechKitCommand", dependencies: ["SpeechKit", "SpeechDetection"], path: "SpeechKitCommand/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "SpeechKitCommandTests", dependencies: ["SpeechKitCommand"], path: "SpeechKitCommand/Tests", swiftSettings: swiftSettings),
        .target(name: "SpeechDetection", path: "SpeechDetection/Sources", resources: [.copy("Resources/SileroVAD.weights"), .copy("Resources/NOTICE.md")], swiftSettings: swiftSettings),
        .testTarget(name: "SpeechDetectionTests", dependencies: ["SpeechDetection"], path: "SpeechDetection/Tests", resources: [.process("Fixtures")], swiftSettings: swiftSettings),
        .target(name: "VoicePrints", path: "VoicePrints/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "VoicePrintsTests", dependencies: ["VoicePrints"], path: "VoicePrints/Tests", swiftSettings: swiftSettings),
        .systemLibrary(name: "CNemoSpeech", path: "SpeakerSeparation/CNemoSpeech"),
        .systemLibrary(name: "COnnxRuntime", path: "SpeakerSeparation/COnnxRuntime"),
        .target(name: "SpeakerSeparation", dependencies: ["CNemoSpeech", "COnnxRuntime", "VoicePrints"], path: "SpeakerSeparation/Sources", swiftSettings: swiftSettings),
        .testTarget(name: "SpeakerSeparationTests", dependencies: ["SpeakerSeparation"], path: "SpeakerSeparation/Tests", resources: [.process("Fixtures")], swiftSettings: swiftSettings),
        .target(
            name: "SpeechKit",
            dependencies: networking.products,
            path: "SpeechKit/Sources",
            exclude: excludedSources,
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "SpeechKitTests",
            dependencies: ["SpeechKit"],
            path: "SpeechKit/Tests",
            exclude: excludedTests,
            resources: [
                .process("Transcription/Fixtures")
            ],
            swiftSettings: swiftSettings
        )
    ] + appleOnlyTargets
)
