import Foundation
import Testing
@testable import SpeechKit

@Suite("Batch transcription integration")
struct TranscriptionIntegrationTests {
    private struct Fixture {
        let fileName: String
        let anchors: [String]
        let minimumAnchorMatches: Int
    }

    private let fixtures: [Fixture] = [
        .init(
            fileName: "clip1_en_intro.mp3",
            anchors: ["hello", "speechkit", "integration", "tests"],
            minimumAnchorMatches: 2
        ),
        .init(
            fileName: "clip2_en_providers.mp3",
            anchors: ["openai", "assembly ai", "assemblyai", "eleven labs", "elevenlabs", "supports"],
            minimumAnchorMatches: 3
        ),
        .init(
            fileName: "clip3_sv_example.mp3",
            anchors: ["hej", "stockholm", "svensk", "transkribering", "speechkit"],
            minimumAnchorMatches: 2
        ),
        .init(
            fileName: "clip4_en_numbers.mp3",
            anchors: ["short", "audio", "four", "numbers", "42", "punctuation"],
            minimumAnchorMatches: 2
        ),
    ]

    private let languageHints = ["en", "sv"]
    private let customVocabulary = ["SpeechKit", "OpenAI", "AssemblyAI", "ElevenLabs", "Stockholm", "transkribering"]

    @Test func openAITranscriptionFixtures() async throws {
        try requireIntegrationEnabled()

        let provider = OpenAITranscriptionProvider(
            configuration: try OpenAIProviderConfiguration(
                access: IntegrationAccess.provider("openai"),
                model: "gpt-4o-mini-transcribe-2025-12-15"
            )
        )

        try await assertProvider(provider, providerName: "OpenAI", fixtures: fixtures)
    }

    @Test func timedTranscriptsCarrySpeakersAndWordTimes() async throws {
        try requireIntegrationEnabled()

        let azure = AzureSpeechTranscriptionProvider(configuration: try .init(
            access: IntegrationAccess.provider("azure"), model: .maiTranscribe25
        ))
        let elevenLabs = ElevenLabsTranscriptionProvider(configuration: .init(access: try IntegrationAccess.provider("elevenlabs")))
        let pcm = try FixtureAudio.pcm16("clip3_sv_example.mp3", sampleRate: 16_000)
        let request = TranscriptionRequest(
            audio: try TranscriptionAudio(
                data: PCM16WAVFile.data(pcmData: pcm, sampleRate: 16_000), fileName: "fixture.wav", mimeType: "audio/wav", fileExtension: "wav"
            ),
            languageHints: ["sv"], customVocabulary: customVocabulary
        )
        let end = Duration.seconds(Double(pcm.count) / 32_000 + 0.5)
        for transcript in [try await azure.transcribeTimed(request), try await elevenLabs.transcribeTimed(request)] {
            #expect(transcript.result.text.lowercased().contains("stockholm"))
            #expect(transcript.turns.allSatisfy { $0.speaker != nil && !$0.words.isEmpty && $0.range.upperBound <= end })
            #expect(transcript.turns.flatMap(\.words).map(\.text).joined(separator: " ").split(separator: " ")
                == transcript.result.text.split(whereSeparator: \.isWhitespace))
        }
    }

    @Test func assemblyAITranscriptionFixtures() async throws {
        try requireIntegrationEnabled()

        let provider = AssemblyAITranscriptionProvider(
            configuration: try AssemblyAIProviderConfiguration(
                access: IntegrationAccess.provider("assemblyai"),
                pollInterval: .seconds(1)
            )
        )

        try await assertProvider(provider, providerName: "AssemblyAI", fixtures: fixtures)
    }

    @Test func elevenLabsBatchTranscriptionFixtures() async throws {
        try requireIntegrationEnabled()

        let provider = ElevenLabsTranscriptionProvider(
            configuration: try ElevenLabsProviderConfiguration(
                access: IntegrationAccess.provider("elevenlabs")
            )
        )

        try await assertProvider(provider, providerName: "ElevenLabs batch", fixtures: fixtures)
    }

    @Test func geminiTranscriptionFixtures() async throws {
        try requireIntegrationEnabled()

        let provider = GeminiTranscriptionProvider(
            configuration: try GeminiProviderConfiguration(access: IntegrationAccess.provider("gemini"))
        )

        try await assertProvider(provider, providerName: "Gemini", fixtures: fixtures)
    }

    @Test func gemini35TranscribeFixtures() async throws {
        try requireIntegrationEnabled()

        let provider = GeminiTranscribeProvider(
            configuration: try GeminiTranscribeProviderConfiguration(
                access: IntegrationAccess.provider("gemini"),
                mode: .smart
            )
        )

        try await assertProvider(
            provider,
            providerName: "Gemini 3.5 Transcribe",
            fixtures: fixtures
        )
    }

    private func assertProvider(
        _ provider: any TranscriptionProvider,
        providerName: String,
        fixtures: [Fixture]
    ) async throws {
        let engine = TranscriptionEngine(provider: provider)

        for fixture in fixtures {
            let audioData = try loadFixtureData(fileName: fixture.fileName)
            let audio = try TranscriptionAudio(
                data: audioData,
                fileName: fixture.fileName,
                mimeType: "audio/mpeg",
                fileExtension: "mp3"
            )
            let request = TranscriptionRequest(
                audio: audio,
                languageHints: languageHints,
                customVocabulary: customVocabulary
            )

            let result = try await engine.transcribe(request)
            let transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(
                !transcript.isEmpty,
                "\(providerName) returned empty text for fixture \(fixture.fileName)"
            )

            let score = anchorScore(actualText: transcript, anchors: fixture.anchors)
            #expect(
                score.matches >= fixture.minimumAnchorMatches,
                "\(providerName) weak transcript for fixture \(fixture.fileName). Matched \(score.matches)/\(score.totalAnchors) anchors. Transcript: \(transcript)"
            )
        }
    }

    private func loadFixtureData(fileName: String, filePath: String = #filePath) throws -> Data {
        let testsDirectory = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        let fixtureURL = testsDirectory
            .appendingPathComponent("Fixtures")
            .appendingPathComponent("Audio")
            .appendingPathComponent(fileName)

        return try Data(contentsOf: fixtureURL)
    }

    private func anchorScore(actualText: String, anchors: [String]) -> (matches: Int, totalAnchors: Int) {
        let transcriptTokens = normalizedTokens(actualText)
        var matches = 0

        for anchor in anchors {
            let anchorTokens = normalizedTokens(anchor)
            if !anchorTokens.isDisjoint(with: transcriptTokens) {
                matches += 1
            }
        }

        return (matches, anchors.count)
    }

    private func normalizedTokens(_ text: String) -> Set<String> {
        let cleanedCharacters = text.lowercased().unicodeScalars.map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        let cleaned = String(cleanedCharacters)
        let tokens = cleaned
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        return Set(tokens)
    }

    private func requireIntegrationEnabled() throws {
        let enabled = ProcessInfo.processInfo.environment["RUN_TRANSCRIPTION_INTEGRATION_TESTS"] == "1"
        if !enabled {
            try Test.cancel("Set RUN_TRANSCRIPTION_INTEGRATION_TESTS=1 to run paid-provider integration tests.")
        }
    }

}
