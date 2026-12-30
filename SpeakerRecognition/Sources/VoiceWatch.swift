import Accelerate
import Foundation
import os
import VoicePrints

nonisolated struct VoicedPieceSegmenter: Sendable {
    static let frameLength = 400
    static let hopLength = 160
    private static let warmupFrames = 50
    private static let closingGapFrames = 40
    private static let maximumPieceSamples = 10 * SpeakerEmbedder.sampleRate
    private static let minimumPieceSamples = SpeakerEmbedder.sampleRate
    private static let floorLevel: Float = -100
    private static let binWidth: Float = 0.5
    private static let speechShare: Float = 0.35

    private var histogram = [Int](repeating: 0, count: 200)
    private var evaluatedFrames = 0
    private var open: (first: Int, last: Int)?
    private var tail: [Float] = []

    mutating func append(_ samples: [Float]) -> [Range<Int>] {
        tail += samples
        var closed: [Range<Int>] = []
        var start = 0
        while start + Self.frameLength <= tail.count {
            let frame = evaluatedFrames
            evaluatedFrames += 1
            let level = 10 * log10(vDSP.meanSquare(tail[start..<start + Self.frameLength]) + 1e-10)
            if let piece = evaluate(frame: frame, isSpeech: classify(level, frame: frame)) { closed.append(piece) }
            start += Self.hopLength
        }
        tail.removeFirst(start)
        return closed
    }

    var currentPiece: Range<Int>? { open.flatMap(Self.piece) }

    mutating func finish() -> Range<Int>? {
        defer { open = nil }
        return open.flatMap(Self.piece)
    }

    private mutating func classify(_ level: Float, frame: Int) -> Bool {
        let bin = min(histogram.count - 1, max(0, Int((level - Self.floorLevel) / Self.binWidth)))
        histogram[bin] += 1
        guard frame >= Self.warmupFrames else { return true }
        let low = percentile(0.05), high = percentile(0.95)
        return level > low + Self.speechShare * (high - low)
    }

    private func percentile(_ fraction: Float) -> Float {
        let target = fraction * Float(evaluatedFrames)
        var cumulative = 0
        for (bin, count) in histogram.enumerated() {
            cumulative += count
            if Float(cumulative) >= target { return Self.floorLevel + (Float(bin) + 0.5) * Self.binWidth }
        }
        return 0
    }

    private mutating func evaluate(frame: Int, isSpeech: Bool) -> Range<Int>? {
        guard let piece = open else {
            if isSpeech { open = (frame, frame) }
            return nil
        }
        if isSpeech {
            guard frame * Self.hopLength + Self.frameLength - piece.first * Self.hopLength > Self.maximumPieceSamples else {
                open = (piece.first, frame)
                return nil
            }
            open = (frame, frame)
            return Self.piece(piece)
        }
        guard frame - piece.last >= Self.closingGapFrames else { return nil }
        open = nil
        return Self.piece(piece)
    }

    private static func piece(_ frames: (first: Int, last: Int)) -> Range<Int>? {
        let range = frames.first * hopLength..<frames.last * hopLength + frameLength
        return range.count >= minimumPieceSamples ? range : nil
    }
}

nonisolated struct VoicedPiece: Sendable {
    let samples: Range<Int>
    let embedding: VoicePrint<SpeakerModel>
}

nonisolated final class VoiceWatch: Sendable {
    static let maximumSamples = 600 * SpeakerEmbedder.sampleRate

    private enum Input: Sendable {
        case audio(Data)
        case limitReached
    }

    private let input: AsyncStream<Input>.Continuation
    private let admittedBytes = OSAllocatedUnfairLock(initialState: 0)
    private let listening: Task<VoiceRecording, any Error>

    init(modelURL: URL, ownVoice: VoicePrint<SpeakerModel>?) {
        let (stream, input) = AsyncStream<Input>.makeStream()
        self.input = input
        listening = Task { try await Self.listen(to: stream, modelURL: modelURL, ownVoice: ownVoice) }
    }

    init(listening: Task<VoiceRecording, any Error>) {
        input = AsyncStream<Input>.makeStream().continuation
        self.listening = listening
    }

    deinit { cancel() }

    func append(_ pcm16: Data) {
        admittedBytes.withLock { count in
            guard count <= Self.maximumSamples * 2 else { return }
            guard pcm16.count <= Self.maximumSamples * 2 - count else {
                count = Self.maximumSamples * 2 + 1
                input.yield(.limitReached)
                input.finish()
                return
            }
            count += pcm16.count
            input.yield(.audio(pcm16))
        }
    }

    func finish() { input.finish() }

    func cancel() {
        input.finish()
        listening.cancel()
    }

    var recording: VoiceRecording {
        get async throws { try await listening.value }
    }

    @concurrent private static func listen(to stream: AsyncStream<Input>, modelURL: URL, ownVoice: VoicePrint<SpeakerModel>?) async throws -> VoiceRecording {
        var listener = VoiceListener(embedder: try SpeakerEmbedder(modelURL: modelURL), ownVoice: ownVoice)
        for await chunk in stream {
            try Task.checkCancellation()
            switch chunk {
            case .audio(let pcm): try await listener.append(pcm)
            case .limitReached: listener.exceedLimit()
            }
        }
        try Task.checkCancellation()
        return try await listener.finish()
    }
}

nonisolated struct VoiceListener: Sendable {
    private static let stepSamples = SpeakerEmbedder.sampleRate

    private let embedder: SpeakerEmbedder
    private let ownVoice: VoicePrint<SpeakerModel>?
    private var pcm = PCM16Audio()
    private var segmenter = VoicedPieceSegmenter()
    private var pieces: [VoicedPiece] = []
    private var windows: [VoicedPiece] = []
    private var isComplete = true

    init(embedder: SpeakerEmbedder, ownVoice: VoicePrint<SpeakerModel>?) {
        self.embedder = embedder
        self.ownVoice = ownVoice
    }

    mutating func append(_ chunk: Data) async throws {
        guard isComplete else { return }
        guard pcm.sampleCount + chunk.count / 2 <= VoiceWatch.maximumSamples else {
            exceedLimit()
            return
        }
        pcm.append(chunk)
        for piece in segmenter.append(PCM16Samples.floats(chunk)) { try await close(piece) }
        if let piece = segmenter.currentPiece { try await listen(to: piece) }
    }

    private mutating func listen(to piece: Range<Int>) async throws {
        var start = max(piece.lowerBound, windows.last.map { $0.samples.lowerBound + Self.stepSamples } ?? 0)
        while start + SpeakerEmbedder.windowSamples <= piece.upperBound {
            try Task.checkCancellation()
            windows.append(try await embedded(start..<start + SpeakerEmbedder.windowSamples))
            start += Self.stepSamples
        }
    }

    private mutating func close(_ piece: Range<Int>) async throws {
        try await listen(to: piece)
        var heard = windows.filter { $0.samples.lowerBound >= piece.lowerBound }
        if heard.last?.samples.upperBound != piece.upperBound {
            heard.append(try await embedded(max(piece.lowerBound, piece.upperBound - SpeakerEmbedder.windowSamples)..<piece.upperBound))
        }
        pieces.append(VoicedPiece(samples: piece, embedding: VoicePrint<SpeakerModel>.mean(of: heard.map(\.embedding))!))
    }

    private func embedded(_ range: Range<Int>) async throws -> VoicedPiece {
        VoicedPiece(samples: range, embedding: try await embedder.embedding(ofWindow: pcm.samples(in: range)))
    }

    mutating func exceedLimit() {
        isComplete = false
        pcm = PCM16Audio()
        pieces = []
        windows = []
    }

    mutating func finish() async throws -> VoiceRecording {
        if isComplete, let piece = segmenter.finish() { try await close(piece) }
        return VoiceRecording(audio: SpeakerAudio(embedder: embedder, pcm: pcm), pieces: pieces, isComplete: isComplete, windows: windows,
                              ownVoice: ownVoice)
    }
}

nonisolated struct VoiceRecording: Sendable {
    static let minimumLearningSamples = 5 * SpeakerEmbedder.sampleRate
    private static let samePieceThreshold: Float = 0.35
    private static let otherWindowThreshold: Float = 0.35
    private static let windowSupportThreshold: Float = 0.5
    private static let differentWindowThreshold: Float = 0.2

    let audio: SpeakerAudio
    let pieces: [VoicedPiece]
    let isComplete: Bool
    let windows: [VoicedPiece]
    let ownVoice: VoicePrint<SpeakerModel>?

    var otherVoiceHeard: Bool {
        guard pieces.count >= 2 else { return false }
        return pieces.indices.contains { index in
            var others = pieces
            others.remove(at: index)
            return pieces[index].embedding.similarity(to: Self.voice(of: others)) < Self.samePieceThreshold
        }
    }

    var requestsLabels: Bool {
        guard let ownVoice else { return otherVoiceHeard }
        guard (pieces + windows).contains(where: { $0.embedding.similarity(to: ownVoice) >= VoiceFilter.ownVoiceThreshold }) else { return false }
        return otherVoiceHeard || windows.count(where: { $0.embedding.similarity(to: ownVoice) < Self.otherWindowThreshold }) >= 2
    }

    var containsMixedVoices: Bool {
        if otherVoiceHeard { return true }
        let supported = windows.indices.filter { index in
            windows.indices.contains { other in
                index != other && windows[index].embedding.similarity(to: windows[other].embedding) >= Self.windowSupportThreshold
            }
        }
        return supported.indices.contains { index in
            supported.prefix(index).contains { other in
                windows[supported[index]].embedding.similarity(to: windows[other].embedding) < Self.differentWindowThreshold
            }
        }
    }

    var learningSample: VoicePrint<SpeakerModel>? {
        guard isComplete, !containsMixedVoices, pieces.reduce(0, { $0 + $1.samples.count }) >= Self.minimumLearningSamples else { return nil }
        return Self.voice(of: pieces)
    }

    private static func voice(of pieces: [VoicedPiece]) -> VoicePrint<SpeakerModel> {
        VoicePrint<SpeakerModel>.mean(of: pieces.map(\.embedding), weights: pieces.map { Float($0.samples.count) })!
    }
}

public nonisolated struct PCM16Audio: Sendable {
    private var chunks: [Data] = []
    private var starts: [Int] = []
    private(set) var sampleCount = 0

    init() {}

    init(_ pcm: Data) { append(pcm) }

    mutating func append(_ pcm: Data) {
        guard pcm.count >= 2 else { return }
        chunks.append(pcm)
        starts.append(sampleCount)
        sampleCount += pcm.count / 2
    }

    @concurrent public func data() async -> Data {
        chunks.reduce(into: Data(capacity: sampleCount * 2)) { $0.append($1) }
    }

    func samples(in range: Range<Int>) -> [Float] {
        let range = range.clamped(to: 0..<sampleCount)
        guard !range.isEmpty else { return [] }
        var first = starts.lastIndex { $0 <= range.lowerBound } ?? 0
        var bytes = Data(capacity: range.count * 2)
        while first < chunks.count, starts[first] < range.upperBound {
            let chunk = chunks[first]
            let lower = max(range.lowerBound - starts[first], 0) * 2
            let upper = min(range.upperBound - starts[first], chunk.count / 2) * 2
            bytes.append(chunk[chunk.startIndex + lower..<chunk.startIndex + upper])
            first += 1
        }
        return PCM16Samples.floats(bytes)
    }
}

nonisolated struct SpeakerAudio: Sendable {
    let embedder: SpeakerEmbedder
    let pcm: PCM16Audio

    @concurrent func embedding(of ranges: [Range<Int>]) async throws -> VoicePrint<SpeakerModel> {
        try await embedder.embedding(of: ranges.flatMap(pcm.samples))
    }
}
