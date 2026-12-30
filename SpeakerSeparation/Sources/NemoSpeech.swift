import CNemoSpeech
import Foundation

struct NemoSpeech: Sendable {
    typealias Handle = OpaquePointer

    let lastError: @convention(c) () -> UnsafePointer<CChar>?
    let createModel: @convention(c) (UnsafePointer<nemo_speech_diar_model_config>, UnsafeMutablePointer<Handle?>) -> Int32
    let destroyModel: @convention(c) (Handle) -> Void
    let speakerCount: @convention(c) (Handle) -> Int32
    let secondsPerFrame: @convention(c) (Handle) -> Double
    let openStream: @convention(c) (Handle, UnsafeMutablePointer<Handle?>) -> Int32
    let push: @convention(c) (Handle, UnsafePointer<Float>?, Int, Int32) -> Int32
    let finish: @convention(c) (Handle) -> Int32
    let closeStream: @convention(c) (Handle) -> Void
    let frameCount: @convention(c) (Handle) -> Int64
    let firstKeptFrame: @convention(c) (Handle) -> Int64
    let copyProbabilities: @convention(c) (Handle, UnsafeMutablePointer<Float>?, Int) -> Int32

    func check(_ status: Int32) throws {
        guard status != 0 else { return }
        throw SpeakerSeparationError.engine(lastError().map { String(cString: $0) } ?? "status \(status)")
    }
}

extension NemoSpeech {
    init(library: URL) throws {
        let library = try NativeLibrary(library)
        self.init(
            lastError: try library.function("nemo_speech_asr_last_error"),
            createModel: try library.function("nemo_speech_diar_create"),
            destroyModel: try library.function("nemo_speech_diar_destroy"),
            speakerCount: try library.function("nemo_speech_diar_num_speakers"),
            secondsPerFrame: try library.function("nemo_speech_diar_seconds_per_frame"),
            openStream: try library.function("nemo_speech_diar_stream_open"),
            push: try library.function("nemo_speech_diar_stream_push_f32"),
            finish: try library.function("nemo_speech_diar_stream_finish"),
            closeStream: try library.function("nemo_speech_diar_stream_close"),
            frameCount: try library.function("nemo_speech_diar_frame_count"),
            firstKeptFrame: try library.function("nemo_speech_diar_frame_probs_start"),
            copyProbabilities: try library.function("nemo_speech_diar_frame_probs")
        )
    }
}
