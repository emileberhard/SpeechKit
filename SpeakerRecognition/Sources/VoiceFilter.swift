import Foundation
import SpeechKit
import VoicePrints

nonisolated struct SpeakerLabel: Equatable, Sendable {
    let speaker: Int
    let speechMilliseconds: Int
    let evidence: [Range<Int>]

    var isJudged: Bool { speechMilliseconds >= VoiceFilter.minimumJudgedMilliseconds }

    func evidenceSamples(sampleRate: Int) -> [Range<Int>] {
        evidence.map { $0.lowerBound * sampleRate / 1_000..<$0.upperBound * sampleRate / 1_000 }
    }
}

nonisolated struct TranscriptVoices: Equatable, Sendable {
    let marksAnotherSpeaker: Bool
    let teaches: Bool

    init(_ transcript: String, linesAreSpeakerTurns: Bool) {
        let spokenLines = transcript.split(whereSeparator: \.isNewline).count { TranscriptSoundEvents.containsSpeech(String($0)) }
        marksAnotherSpeaker = linesAreSpeakerTurns && spokenLines > 1
        teaches = spokenLines > 0 && !marksAnotherSpeaker
    }
}

nonisolated enum VoiceFilter {
    static let ownVoiceThreshold: Float = 0.45
    static let minimumJudgedMilliseconds = 1_000
    private static let longLabelMilliseconds = 2_000
    private static let evidenceMilliseconds = 6_000
    private static let longRejectionThreshold: Float = 0.35
    private static let shortRejectionThreshold: Float = 0.3
    private static let mergeGapMilliseconds = 150
    private static let paddingMilliseconds = 50

    static func labels(in phrases: [SpeakerPhrase]) -> [SpeakerLabel] {
        let words = Dictionary(grouping: phrases, by: \.speaker).mapValues { phrases in
            phrases.flatMap(\.words).compactMap { word -> Range<Int>? in
                guard let start = milliseconds(word.lowerBound), let end = milliseconds(word.upperBound), end > start else { return nil }
                return start..<end
            }
        }
        return words.keys.sorted().map { speaker in
            let spans = merged(words[speaker] ?? [])
            var remaining = evidenceMilliseconds
            let evidence = spans
                .map { max(0, $0.lowerBound - paddingMilliseconds)..<$0.upperBound + paddingMilliseconds }
                .sorted { $0.count > $1.count }
                .compactMap { span -> Range<Int>? in
                    guard remaining > 0 else { return nil }
                    defer { remaining -= span.count }
                    return span.lowerBound..<span.lowerBound + min(span.count, remaining)
                }
            return SpeakerLabel(speaker: speaker, speechMilliseconds: spans.reduce(0) { $0 + $1.count }, evidence: evidence)
        }
    }

    static func keptSpeakers(of labels: [SpeakerLabel], embeddings: [Int: VoicePrint<SpeakerModel>], ownVoice: VoicePrint<SpeakerModel>,
                             dropsUnjudged: Bool) -> Set<Int>? {
        let judged = labels.filter(\.isJudged).compactMap { label in
            embeddings[label.speaker].map { (label: label, embedding: $0) }
        }
        let anchors = judged.filter { $0.embedding.similarity(to: ownVoice) >= ownVoiceThreshold }
        guard let anchor = anchors.max(by: { $0.embedding.similarity(to: ownVoice) < $1.embedding.similarity(to: ownVoice) }) else { return nil }
        let rejected = judged.filter { label, embedding in
            let threshold = label.speechMilliseconds < longLabelMilliseconds ? shortRejectionThreshold : longRejectionThreshold
            return label.speaker != anchor.label.speaker
                && embedding.similarity(to: anchor.embedding) < threshold
                && embedding.similarity(to: ownVoice) < threshold
        }.map { $0.label.speaker }
        let unjudged = dropsUnjudged ? labels.filter { !$0.isJudged }.map(\.speaker) : []
        let dropped = Set(rejected + unjudged)
        guard !dropped.isEmpty else { return nil }
        return Set(labels.map(\.speaker)).subtracting(dropped)
    }

    static func text(of phrases: [SpeakerPhrase], keeping speakers: Set<Int>) -> String {
        phrases.filter { speakers.contains($0.speaker) }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func milliseconds(_ duration: Duration) -> Int? {
        guard duration >= .zero else { return nil }
        let components = duration.components
        let seconds = components.seconds.multipliedReportingOverflow(by: 1_000)
        guard !seconds.overflow else { return nil }
        let total = seconds.partialValue.addingReportingOverflow(components.attoseconds / 1_000_000_000_000_000)
        guard !total.overflow, let value = Int(exactly: total.partialValue),
              value <= Int.max / SpeakerEmbedder.sampleRate - paddingMilliseconds else { return nil }
        return value
    }

    private static func merged(_ spans: [Range<Int>]) -> [Range<Int>] {
        spans.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { merged, span in
            if let last = merged.last, span.lowerBound - last.upperBound <= mergeGapMilliseconds {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
    }
}
