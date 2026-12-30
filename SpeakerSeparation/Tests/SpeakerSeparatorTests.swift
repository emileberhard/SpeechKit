import Foundation
import Synchronization
import Testing
@testable import SpeakerSeparation

private struct FakeStream {
    var samples = 0
    var isFinished = false
}

private let framesKept = 6
private let closed = Mutex<[String]>([])

private func fake(_ stream: OpaquePointer) -> UnsafeMutablePointer<FakeStream> {
    UnsafeMutablePointer(stream)
}

extension NemoSpeech {
    fileprivate static func fake(
        speakerCount: @escaping @convention(c) (Handle) -> Int32 = { _ in 2 },
        destroyModel: @escaping @convention(c) (Handle) -> Void = { UnsafeMutablePointer<UInt8>($0).deallocate() },
        closeStream: @escaping @convention(c) (Handle) -> Void = { SpeakerSeparationTests.fake($0).deallocate() }
    ) -> NemoSpeech {
        NemoSpeech(
            lastError: { UnsafePointer(strdup("Too loud")) },
            createModel: { settings, model in
                guard settings.pointee.size > 0, settings.pointee.preset == nil else { return 1 }
                model.pointee = OpaquePointer(UnsafeMutablePointer<UInt8>.allocate(capacity: 1))
                return 0
            },
            destroyModel: destroyModel,
            speakerCount: speakerCount,
            secondsPerFrame: { _ in 0.01 },
            openStream: { _, stream in
                let state = UnsafeMutablePointer<FakeStream>.allocate(capacity: 1)
                state.initialize(to: FakeStream())
                stream.pointee = OpaquePointer(state)
                return 0
            },
            push: { stream, samples, count, rate in
                guard rate == 16_000, samples?.pointee != 9 else { return 3 }
                SpeakerSeparationTests.fake(stream).pointee.samples += count
                return 0
            },
            finish: { stream in
                SpeakerSeparationTests.fake(stream).pointee.isFinished = true
                return 0
            },
            closeStream: closeStream,
            frameCount: { stream in
                let state = SpeakerSeparationTests.fake(stream).pointee
                return Int64(state.samples / 160 + (state.isFinished ? 2 : 0))
            },
            firstKeptFrame: { stream in
                let state = SpeakerSeparationTests.fake(stream).pointee
                return Int64(max(0, state.samples / 160 - framesKept))
            },
            copyProbabilities: { _, buffer, capacity in
                for index in 0..<capacity { buffer![index] = Float(index) }
                return 0
            }
        )
    }
}

@Suite struct SpeakerSeparatorTests {
    private static let configuration = SpeakerSeparatorConfiguration(
        library: URL(filePath: "/library"), model: URL(filePath: "/model"),
        geometry: .init(chunkFrames: 6, rightContextFrames: 1, queueFrames: 264, speakerCacheFrames: 264, updatePeriodFrames: 222)
    )

    @Test func framesFollowTheSoundAndEndWithIt() async throws {
        let separator = try SpeakerSeparator(engine: .fake(), configuration: Self.configuration)
        #expect(separator.speakerCount == 2 && separator.samplesPerFrame == 160)
        let stream = try await separator.stream()
        let heard = try await stream.hear([Float](repeating: 0, count: 330))
        #expect(heard.frames == 0..<2)
        #expect(heard[1] == [2, 3])
        #expect(try await stream.finish().frames == 0..<3)
    }

    @Test func framesKeepTheirNumbersOnceTheEngineDropsOldOnes() async throws {
        let stream = try await SpeakerSeparator(engine: .fake(), configuration: Self.configuration).stream()
        let heard = try await stream.hear([Float](repeating: 0, count: 1_600))
        #expect(heard.frames == 4..<10)
        #expect(heard[4] == [0, 1] && heard[9] == [10, 11])
    }

    @Test func theEnginesOwnWordsExplainAFailure() async throws {
        let stream = try await SpeakerSeparator(engine: .fake(), configuration: Self.configuration).stream()
        await #expect(throws: SpeakerSeparationError.engine("Too loud")) { try await stream.hear([9]) }
    }

    @Test func theLastStreamClosesBeforeItsModelAndBothBeforeTheCallerGoesOn() async throws {
        func listen() async throws {
            let engine = NemoSpeech.fake(
                destroyModel: { _ in closed.withLock { $0.append("model") } },
                closeStream: { _ in
                    Thread.sleep(forTimeInterval: 0.01)
                    closed.withLock { $0.append("stream") }
                }
            )
            let stream = try await SpeakerSeparator(engine: engine, configuration: Self.configuration).stream()
            _ = try await stream.hear([0])
        }
        try await listen()
        #expect(closed.withLock { $0 } == ["stream", "model"])
    }

    @Test func aModelWithoutSpeakersIsRefused() {
        #expect(throws: SpeakerSeparationError.unusableModel) {
            try SpeakerSeparator(engine: .fake(speakerCount: { _ in 0 }), configuration: Self.configuration)
        }
    }

    @Test func aMissingLibraryIsReported() {
        #expect {
            try SpeakerSeparator(configuration: Self.configuration)
        } throws: { error in
            guard case SpeakerSeparationError.library = error else { return false }
            return true
        }
    }
}
