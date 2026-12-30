import COnnxRuntime
import Foundation

struct OnnxRuntime: @unchecked Sendable {
    let api: UnsafePointer<OrtApi>

    init(library: URL) throws {
        let base: @convention(c) () -> UnsafePointer<OrtApiBase>? = try NativeLibrary(library).function("OrtGetApiBase")
        guard let api = base()?.pointee.GetApi(UInt32(ORT_API_VERSION)) else {
            throw SpeakerSeparationError.library("ONNX Runtime is older than \(ORT_API_VERSION)")
        }
        self.api = api
    }

    func made<Value>(_ make: (UnsafeMutablePointer<Value?>) -> OrtStatusPtr?) throws -> Value {
        var value: Value?
        try check(make(&value))
        guard let value else { throw SpeakerSeparationError.engine("ONNX Runtime returned nothing") }
        return value
    }

    func check(_ status: OrtStatusPtr?) throws {
        guard let status else { return }
        defer { api.pointee.ReleaseStatus(status) }
        throw SpeakerSeparationError.engine(api.pointee.GetErrorMessage(status).map { String(cString: $0) } ?? "ONNX Runtime failed")
    }
}
