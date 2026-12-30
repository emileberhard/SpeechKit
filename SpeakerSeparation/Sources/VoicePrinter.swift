import COnnxRuntime
import Foundation
import VoicePrints

public actor VoicePrinter<Model: VoicePrintModel> {
    private struct Loaded: @unchecked Sendable {
        let environment: OpaquePointer
        let session: OpaquePointer
        let memory: OpaquePointer
    }

    private nonisolated let thread = EngineThread("VoicePrinter")
    private let runtime: OnnxRuntime
    private let loaded: Loaded
    private let input: String
    private let output: String

    public nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }

    public init(library: URL, model: URL, threads: Int) throws {
        let runtime = try OnnxRuntime(library: library)
        let api = runtime.api.pointee
        var release: [() -> Void] = []
        defer { for action in release.reversed() { action() } }

        let environment: OpaquePointer = try runtime.made { api.CreateEnv(ORT_LOGGING_LEVEL_WARNING, "VoicePrinter", $0) }
        release.append { api.ReleaseEnv(environment) }
        let options: OpaquePointer = try runtime.made { api.CreateSessionOptions($0) }
        defer { api.ReleaseSessionOptions(options) }
        try runtime.check(api.SetIntraOpNumThreads(options, Int32(threads)))
        let session: OpaquePointer = try runtime.made { api.CreateSession(environment, model.path(percentEncoded: false), options, $0) }
        release.append { api.ReleaseSession(session) }
        let memory: OpaquePointer = try runtime.made { api.CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, $0) }
        release.append { api.ReleaseMemoryInfo(memory) }

        var inputs = 0
        try runtime.check(api.SessionGetInputCount(session, &inputs))
        guard inputs == 1 else { throw SpeakerSeparationError.unusableModel }
        input = try Self.name(runtime) { api.SessionGetInputName(session, 0, $0, $1) }
        output = try Self.name(runtime) { api.SessionGetOutputName(session, 0, $0, $1) }

        release = []
        self.runtime = runtime
        loaded = Loaded(environment: environment, session: session, memory: memory)
    }

    deinit {
        let api = runtime.api.pointee
        api.ReleaseMemoryInfo(loaded.memory)
        api.ReleaseSession(loaded.session)
        api.ReleaseEnv(loaded.environment)
    }

    public func print(of samples: [Float]) throws -> VoicePrint<Model> {
        let values = try run(samples)
        guard values.count == Model.dimension else { throw SpeakerSeparationError.unusableModel }
        guard let print = VoicePrint<Model>(normalizing: values) else { throw SpeakerSeparationError.noVoice }
        return print
    }

    private func run(_ samples: [Float]) throws -> [Float] {
        let api = runtime.api.pointee
        var samples = samples
        return try samples.withUnsafeMutableBytes { sound in
            let shape = [1, Int64(sound.count / MemoryLayout<Float>.size)]
            let audio: OpaquePointer = try runtime.made {
                api.CreateTensorWithDataAsOrtValue(
                    loaded.memory, sound.baseAddress, sound.count, shape, shape.count, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, $0
                )
            }
            defer { api.ReleaseValue(audio) }
            let result: OpaquePointer = try input.withCString { input in
                try output.withCString { output in
                    try runtime.made { api.Run(loaded.session, nil, [input], [audio], 1, [output], 1, $0) }
                }
            }
            defer { api.ReleaseValue(result) }
            let shapeInfo: OpaquePointer = try runtime.made { api.GetTensorTypeAndShape(result, $0) }
            defer { api.ReleaseTensorTypeAndShapeInfo(shapeInfo) }
            var kind = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED
            try runtime.check(api.GetTensorElementType(shapeInfo, &kind))
            guard kind == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT else { throw SpeakerSeparationError.unusableModel }
            var count = 0
            try runtime.check(api.GetTensorShapeElementCount(shapeInfo, &count))
            let values: UnsafeMutableRawPointer = try runtime.made { api.GetTensorMutableData(result, $0) }
            return Array(UnsafeBufferPointer(start: values.assumingMemoryBound(to: Float.self), count: count))
        }
    }

    private static func name(
        _ runtime: OnnxRuntime,
        _ read: (UnsafeMutablePointer<OrtAllocator>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> OrtStatusPtr?
    ) throws -> String {
        let allocator: UnsafeMutablePointer<OrtAllocator> = try runtime.made { runtime.api.pointee.GetAllocatorWithDefaultOptions($0) }
        let name: UnsafeMutablePointer<CChar> = try runtime.made { read(allocator, $0) }
        defer { _ = runtime.api.pointee.AllocatorFree(allocator, name) }
        return String(cString: name)
    }
}
