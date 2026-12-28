import Foundation

struct MultipartFormDataBuilder {
    private let boundary = UUID().uuidString
    private var parts = Data()

    var contentType: String { "multipart/form-data; boundary=\(boundary)" }

    private var closingDelimiter: Data { Data("--\(boundary)--\r\n".utf8) }

    mutating func addField(name: String, value: String) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        append("\(value)\r\n")
    }

    mutating func addFile(name: String, fileName: String, mimeType: String, data: Data) {
        appendFileHeader(name: name, fileName: fileName, mimeType: mimeType)
        parts.append(data)
        append("\r\n")
    }

    /// Framing for an audio part whose bytes arrive after the request starts.
    func streamingFile(name: String, fileName: String, mimeType: String) -> (prefix: Data, suffix: Data) {
        var builder = self
        builder.appendFileHeader(name: name, fileName: fileName, mimeType: mimeType)
        return (builder.parts, Data("\r\n".utf8) + closingDelimiter)
    }

    private mutating func appendFileHeader(name: String, fileName: String, mimeType: String) {
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(fileName)\"\r\n")
        append("Content-Type: \(mimeType)\r\n\r\n")
    }

    mutating func addArrayField(name: String, values: [String]) {
        for value in values {
            addField(name: name, value: value)
        }
    }

    mutating func finish() -> Data {
        parts.append(closingDelimiter)
        return parts
    }

    private mutating func append(_ string: String) {
        parts.append(contentsOf: string.utf8)
    }
}
