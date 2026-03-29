import Foundation

enum FileIO {
    static let parserVersion = "0.1.0"

    static func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func writeText(_ text: String, to url: URL) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        try ensureDirectory(url.deletingLastPathComponent())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        try data.write(to: url)
    }

    static func readData(_ path: String) throws -> Data {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError(message: "Input file does not exist: \(path)")
        }
        return try Data(contentsOf: url)
    }

    static func inputType(for path: String) throws -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "pdf":
            return "pdf"
        case "png", "jpg", "jpeg", "tif", "tiff":
            return "image"
        default:
            throw CLIError(message: "Unsupported input type: .\(ext)")
        }
    }

    static func timestampString(date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let raw = formatter.string(from: date)
        return raw
            .replacingOccurrences(of: ":", with: "-")
    }

    static func slug(for path: String) -> String {
        let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let lowered = base.lowercased()
        let replaced = lowered.replacingOccurrences(
            of: #"[^a-z0-9]+"#,
            with: "-",
            options: .regularExpression
        )
        return replaced.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func rootOutputDirectories(for outDir: String) throws -> (debug: URL, csv: URL) {
        let root = URL(fileURLWithPath: outDir, isDirectory: true)
        let debug = root.appendingPathComponent("debug", isDirectory: true)
        let csv = root.appendingPathComponent("csv", isDirectory: true)
        try ensureDirectory(debug)
        try ensureDirectory(csv)
        return (debug, csv)
    }
}

extension JSONDecoder {
    static func statementParserDecoder() -> JSONDecoder {
        JSONDecoder()
    }
}

