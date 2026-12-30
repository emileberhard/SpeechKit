import CNemoSpeech
import Foundation

public struct SpeakerSeparatorConfiguration: Sendable {
    public struct Geometry: Sendable {
        public let chunkFrames: Int
        public let rightContextFrames: Int
        public let queueFrames: Int
        public let speakerCacheFrames: Int
        public let updatePeriodFrames: Int

        public init(
            chunkFrames: Int, rightContextFrames: Int, queueFrames: Int, speakerCacheFrames: Int, updatePeriodFrames: Int
        ) {
            self.chunkFrames = chunkFrames
            self.rightContextFrames = rightContextFrames
            self.queueFrames = queueFrames
            self.speakerCacheFrames = speakerCacheFrames
            self.updatePeriodFrames = updatePeriodFrames
        }
    }

    public let library: URL
    public let model: URL
    public let geometry: Geometry

    public init(library: URL, model: URL, geometry: Geometry) {
        self.library = library
        self.model = model
        self.geometry = geometry
    }
}

public actor SpeakerSeparator {
    public static let sampleRate = 16_000

    public nonisolated let speakerCount: Int
    public nonisolated let samplesPerFrame: Int
    private nonisolated let thread = EngineThread("SpeakerSeparator")
    fileprivate nonisolated let engine: NemoSpeech
    private let model: Opened

    public nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }

    public init(configuration: SpeakerSeparatorConfiguration) throws {
        try self.init(engine: NemoSpeech(library: configuration.library), configuration: configuration)
    }

    init(engine: NemoSpeech, configuration: SpeakerSeparatorConfiguration) throws {
        let geometry = configuration.geometry
        var handle: NemoSpeech.Handle?
        try configuration.model.path(percentEncoded: false).withCString { path in
            try "v3-streaming".withCString { preset in
                var settings = nemo_speech_diar_model_config(
                    size: MemoryLayout<nemo_speech_diar_model_config>.size,
                    model_path: path,
                    gpu: 0,
                    preset: preset,
                    chunk_frames: Int32(geometry.chunkFrames),
                    right_context_frames: Int32(geometry.rightContextFrames),
                    left_context_frames: -1,
                    fifo_frames: Int32(geometry.queueFrames),
                    spkcache_frames: Int32(geometry.speakerCacheFrames),
                    update_period_frames: Int32(geometry.updatePeriodFrames)
                )
                try engine.check(engine.createModel(&settings, &handle))
            }
        }
        guard let handle else { throw SpeakerSeparationError.unusableModel }
        speakerCount = Int(engine.speakerCount(handle))
        samplesPerFrame = Int((engine.secondsPerFrame(handle) * Double(Self.sampleRate)).rounded())
        self.engine = engine
        model = Opened(handle: handle)
        guard speakerCount > 0, samplesPerFrame > 0 else { throw SpeakerSeparationError.unusableModel }
    }

    deinit {
        engine.destroyModel(model.handle)
    }

    public func stream() throws -> SpeakerStream {
        var handle: NemoSpeech.Handle?
        try engine.check(engine.openStream(model.handle, &handle))
        guard let handle else { throw SpeakerSeparationError.unusableModel }
        return SpeakerStream(separator: self, opened: Opened(handle: handle))
    }
}

private struct Opened: @unchecked Sendable {
    let handle: NemoSpeech.Handle
}

public actor SpeakerStream {
    private let separator: SpeakerSeparator
    private let handle: NemoSpeech.Handle
    private var heardSamples = 0

    public nonisolated var unownedExecutor: UnownedSerialExecutor { separator.unownedExecutor }

    fileprivate init(separator: SpeakerSeparator, opened: Opened) {
        self.separator = separator
        handle = opened.handle
    }

    isolated deinit {
        separator.engine.closeStream(handle)
    }

    public func hear(_ samples: [Float]) throws -> SpeakerActivity {
        let engine = separator.engine
        try engine.check(engine.push(handle, samples, samples.count, Int32(SpeakerSeparator.sampleRate)))
        heardSamples += samples.count
        return try activity()
    }

    public func finish() throws -> SpeakerActivity {
        try separator.engine.check(separator.engine.finish(handle))
        return try activity()
    }

    private func activity() throws -> SpeakerActivity {
        let engine = separator.engine
        let first = Int(engine.firstKeptFrame(handle))
        let count = (Int(engine.frameCount(handle)) - first) * separator.speakerCount
        var status: Int32 = 0
        var probabilities = [Float](unsafeUninitializedCapacity: count) { buffer, initialized in
            status = engine.copyProbabilities(handle, buffer.baseAddress, count)
            initialized = status == 0 ? count : 0
        }
        try engine.check(status)
        let heardFrames = (heardSamples + separator.samplesPerFrame - 1) / separator.samplesPerFrame
        probabilities.removeLast(max(0, probabilities.count - max(0, heardFrames - first) * separator.speakerCount))
        return SpeakerActivity(speakerCount: separator.speakerCount, firstFrame: first, probabilities: probabilities)
    }
}

public struct SpeakerActivity: Equatable, Sendable {
    public let speakerCount: Int
    public let frames: Range<Int>
    private let probabilities: [Float]

    public init(speakerCount: Int, firstFrame: Int, probabilities: [Float]) {
        precondition(probabilities.count.isMultiple(of: speakerCount), "Every frame needs a probability for each speaker")
        self.speakerCount = speakerCount
        self.probabilities = probabilities
        frames = firstFrame..<firstFrame + probabilities.count / speakerCount
    }

    public subscript(frame: Int) -> ArraySlice<Float> {
        let offset = (frame - frames.lowerBound) * speakerCount
        return probabilities[offset..<offset + speakerCount]
    }
}
