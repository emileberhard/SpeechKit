import Dispatch
import Foundation

public enum SpeakerSeparationError: Error, Equatable, Sendable {
    case library(String)
    case engine(String)
    case unusableModel
    case noVoice
}

struct NativeLibrary {
    private let handle: UnsafeMutableRawPointer

    init(_ file: URL) throws {
        guard let handle = dlopen(file.path(percentEncoded: false), RTLD_NOW | RTLD_LOCAL) else {
            throw SpeakerSeparationError.library(dlerror().map { String(cString: $0) } ?? file.lastPathComponent)
        }
        self.handle = handle
    }

    func function<Function>(_ name: String) throws -> Function {
        guard let address = dlsym(handle, name) else { throw SpeakerSeparationError.library("\(name) is missing") }
        return unsafeBitCast(address, to: Function.self)
    }
}

final class EngineThread: SerialExecutor {
    private let queue: DispatchQueue

    init(_ label: String) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }
}
