import Foundation
import SpeechKit
import os

extension RecordingFileSystem {
    static func claim(_ directory: URL) throws -> FileHandle {
        try directory.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileNoSuchFile) }
            let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
    }
}

public final class DictationExportStaging {
    public let directory: URL
    private let marker: URL
    private let lock: FileHandle

    public init(in parent: URL) throws {
        lock = try RecordingFileSystem.claim(parent)
        marker = Self.marker(in: parent)
        try Self.reclaim(marker)
        let id = UUID()
        directory = Self.directory(for: id, in: parent)
        try RecordingFileSystem.replaceFile(marker, with: Data(id.uuidString.utf8))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    deinit {
        withExtendedLifetime(lock) {
            do {
                try RecordingFileSystem.remove(directory)
                try RecordingFileSystem.remove(marker)
            } catch {
                Logger(subsystem: "SpeechKit", category: "DictationExport").error("Could not clear interrupted export staging: \((error as NSError).code)")
            }
        }
    }

    public static func reclaimInterrupted(in parent: URL) throws {
        let marker = marker(in: parent)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        let lock = try RecordingFileSystem.claim(parent)
        try withExtendedLifetime(lock) { try reclaim(marker) }
    }

    private static func reclaim(_ marker: URL) throws {
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        guard let id = UUID(uuidString: try String(contentsOf: marker, encoding: .utf8)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try RecordingFileSystem.remove(directory(for: id, in: marker.deletingLastPathComponent()))
        try RecordingFileSystem.remove(marker)
    }

    private static func marker(in parent: URL) -> URL {
        parent.appending(path: ".dictation-export-v1")
    }

    private static func directory(for id: UUID, in parent: URL) -> URL {
        parent.appending(path: ".pending-export-\(id.uuidString)", directoryHint: .isDirectory)
    }
}
