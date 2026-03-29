import Foundation

private enum MCPTrace {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["STATEMENT_PARSER_MCP_TRACE"] == "1"
    }

    static func log(_ message: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("[statement-parser-mcp] \(message)\n".utf8))
    }

    static func preview(data: Data, limit: Int = 240) -> String {
        let prefix = data.prefix(limit)
        let text = String(decoding: prefix, as: UTF8.self)
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        if data.count > limit {
            return "\(escaped)... [\(data.count) bytes total]"
        }
        return "\(escaped) [\(data.count) bytes]"
    }
}

private enum MCPError: Error {
    case invalidRequest(String)
    case methodNotFound(String)
}

private struct MCPToolDescriptor {
    let name: String
    let description: String
    let inputSchema: [String: Any]

    var jsonObject: [String: Any] {
        [
            "name": name,
            "description": description,
            "inputSchema": inputSchema,
        ]
    }
}

private struct MCPToolExecutionResult {
    let value: [String: Any]
    let isError: Bool
}

private final class MCPMessageStream {
    private enum FramingMode {
        case contentLength
        case newlineDelimitedJSON
    }

    private let input: FileHandle
    private let output: FileHandle
    private var buffer = Data()
    private var framingMode: FramingMode = .contentLength

    init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput) {
        self.input = input
        self.output = output
        MCPTrace.log("message stream initialized")
    }

    func readMessage() throws -> [String: Any]? {
        while true {
            if let message = try extractMessageFromBuffer() {
                MCPTrace.log("message extracted from buffer")
                return message
            }

            MCPTrace.log("waiting for stdin bytes")
            let chunk = input.availableData
            if chunk.isEmpty {
                if buffer.isEmpty {
                    MCPTrace.log("stdin reached EOF with empty buffer")
                    return nil
                }
                MCPTrace.log("stdin reached EOF with partial buffer")
                throw MCPError.invalidRequest("Unexpected end of input")
            }
            MCPTrace.log("read \(chunk.count) byte(s) from stdin")
            MCPTrace.log("stdin preview: \(MCPTrace.preview(data: chunk))")
            buffer.append(chunk)
        }
    }

    func writeMessage(_ payload: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        switch framingMode {
        case .contentLength:
            let header = "Content-Length: \(data.count)\r\n\r\n"
            MCPTrace.log("writing response with content length \(data.count)")
            output.write(Data(header.utf8))
            output.write(data)
        case .newlineDelimitedJSON:
            MCPTrace.log("writing newline-delimited JSON response with \(data.count) byte(s)")
            output.write(data)
            output.write(Data("\n".utf8))
        }
    }

    private func extractMessageFromBuffer() throws -> [String: Any]? {
        if let lineDelimitedMessage = try extractLineDelimitedMessageFromBuffer() {
            framingMode = .newlineDelimitedJSON
            return lineDelimitedMessage
        }

        let separators = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)]
        guard let match = separators.compactMap({ separator -> (Range<Data.Index>, Int)? in
            guard let range = buffer.range(of: separator) else { return nil }
            return (range, separator.count)
        }).min(by: { $0.0.lowerBound < $1.0.lowerBound }) else {
            MCPTrace.log("buffer has \(buffer.count) byte(s) without complete header separator yet")
            return nil
        }
        let (headerRange, separatorLength) = match

        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw MCPError.invalidRequest("Invalid header encoding")
        }
        MCPTrace.log(
            "parsed header block: \(headerString.replacingOccurrences(of: "\r\n", with: " | ").replacingOccurrences(of: "\n", with: " | "))"
        )

        var contentLength: Int?
        for line in headerString.components(separatedBy: .newlines) where !line.isEmpty {
            let pieces = line.split(separator: ":", maxSplits: 1).map(String.init)
            if pieces.count == 2, pieces[0].lowercased() == "content-length" {
                contentLength = Int(pieces[1].trimmingCharacters(in: .whitespaces))
            }
        }

        guard let contentLength else {
            throw MCPError.invalidRequest("Missing Content-Length header")
        }

        let bodyStart = headerRange.lowerBound + separatorLength
        let availableBodyBytes = buffer.count - bodyStart
        guard buffer.count >= bodyStart + contentLength else {
            MCPTrace.log(
                "header parsed but body incomplete: need \(contentLength) byte(s), have \(availableBodyBytes)"
            )
            return nil
        }

        let body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        buffer.removeSubrange(0..<(bodyStart + contentLength))
        framingMode = .contentLength

        let object = try JSONSerialization.jsonObject(with: body, options: [])
        guard let message = object as? [String: Any] else {
            throw MCPError.invalidRequest("Expected a JSON object")
        }
        MCPTrace.log("parsed message object with keys: \(message.keys.sorted())")
        return message
    }

    private func extractLineDelimitedMessageFromBuffer() throws -> [String: Any]? {
        guard let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
            return nil
        }

        let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
        buffer.removeSubrange(buffer.startIndex...newlineIndex)

        let trimmed = String(decoding: lineData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            MCPTrace.log("discarded empty newline-delimited frame")
            return nil
        }

        MCPTrace.log("attempting newline-delimited JSON frame: \(trimmed)")
        guard let data = trimmed.data(using: .utf8) else {
            throw MCPError.invalidRequest("Invalid newline-delimited JSON encoding")
        }

        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let message = object as? [String: Any] else {
            throw MCPError.invalidRequest("Expected a JSON object")
        }
        MCPTrace.log("parsed newline-delimited message object with keys: \(message.keys.sorted())")
        return message
    }
}

private struct MCPToolHandler {
    let defaultOutDir: String

    func listTools() -> [[String: Any]] {
        [
            MCPToolDescriptor(
                name: "parse_statements",
                description: "Parse one or more local BMO credit card statement files, preserve per-statement debug artifacts, and write a combined CSV for successful parses.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "paths": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Absolute or relative local file paths to statement PDFs or images."
                        ],
                        "out_dir": [
                            "type": "string",
                            "description": "Output root for per-statement artifacts and batch outputs. Defaults to ./output."
                        ],
                        "combined_csv_name": [
                            "type": "string",
                            "description": "Optional filename for the combined CSV."
                        ],
                        "strict_mode": [
                            "type": "boolean",
                            "description": "When true, any per-file failure makes the tool return an overall error after writing artifacts."
                        ],
                    ],
                    "required": ["paths"],
                    "additionalProperties": false,
                ]
            ).jsonObject,
            MCPToolDescriptor(
                name: "validate_statement_json",
                description: "Validate an existing canonical statement JSON file produced by this parser.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "json_path": [
                            "type": "string",
                            "description": "Path to validated-output.json or another canonical JSON file."
                        ],
                    ],
                    "required": ["json_path"],
                    "additionalProperties": false,
                ]
            ).jsonObject,
            MCPToolDescriptor(
                name: "inspect_parse_artifacts",
                description: "Inspect a prior parse run directory and return key artifact paths and statement summary metadata.",
                inputSchema: [
                    "type": "object",
                    "properties": [
                        "run_dir": [
                            "type": "string",
                            "description": "Path to a statement parse debug run directory."
                        ],
                    ],
                    "required": ["run_dir"],
                    "additionalProperties": false,
                ]
            ).jsonObject,
        ]
    }

    func callTool(name: String, arguments: [String: Any]) -> MCPToolExecutionResult {
        do {
            switch name {
            case "parse_statements":
                let paths = try requireStringArray(arguments, key: "paths")
                let outDir = (arguments["out_dir"] as? String) ?? defaultOutDir
                let combinedCSVName = arguments["combined_csv_name"] as? String
                let strictMode = (arguments["strict_mode"] as? Bool) ?? false
                do {
                    let result = try StatementParserService.parseBatch(
                        options: BatchParseOptions(
                            paths: paths,
                            outDir: outDir,
                            combinedCSVName: combinedCSVName,
                            strictMode: strictMode
                        )
                    )
                    return structuredResult(from: result, isError: false)
                } catch let error as StrictBatchParseError {
                    return structuredResult(from: error.result, isError: true)
                }
            case "validate_statement_json":
                let jsonPath = try requireString(arguments, key: "json_path")
                let result = try StatementParserService.validate(jsonPath: jsonPath)
                return structuredResult(from: result, isError: false)
            case "inspect_parse_artifacts":
                let runDir = try requireString(arguments, key: "run_dir")
                let result = try StatementParserService.inspectArtifacts(runDirectory: runDir)
                return structuredResult(from: result, isError: false)
            default:
                return errorResult(message: "Unknown tool: \(name)")
            }
        } catch {
            return errorResult(message: error.localizedDescription)
        }
    }

    private func structuredResult<T: Encodable>(from value: T, isError: Bool) -> MCPToolExecutionResult {
        do {
            let data = try JSONEncoder.pretty.encode(value)
            let json = try JSONSerialization.jsonObject(with: data, options: [])
            guard let object = json as? [String: Any] else {
                return errorResult(message: "Failed to encode tool result")
            }
            return MCPToolExecutionResult(
                value: [
                    "content": [
                        [
                            "type": "text",
                            "text": String(decoding: data, as: UTF8.self),
                        ]
                    ],
                    "structuredContent": object,
                    "isError": isError,
                ],
                isError: isError
            )
        } catch {
            return errorResult(message: error.localizedDescription)
        }
    }

    private func errorResult(message: String) -> MCPToolExecutionResult {
        MCPToolExecutionResult(
            value: [
                "content": [
                    [
                        "type": "text",
                        "text": message,
                    ]
                ],
                "isError": true,
            ],
            isError: true
        )
    }

    private func requireString(_ arguments: [String: Any], key: String) throws -> String {
        guard let value = arguments[key] as? String, !value.isEmpty else {
            throw CLIError(message: "Missing required string argument: \(key)")
        }
        return value
    }

    private func requireStringArray(_ arguments: [String: Any], key: String) throws -> [String] {
        guard let value = arguments[key] as? [String], !value.isEmpty else {
            throw CLIError(message: "Missing required array argument: \(key)")
        }
        return value
    }
}

private final class MCPServer {
    private let stream: MCPMessageStream
    private let toolHandler: MCPToolHandler

    init(stream: MCPMessageStream, toolHandler: MCPToolHandler) {
        self.stream = stream
        self.toolHandler = toolHandler
    }

    func run() throws {
        MCPTrace.log("server run loop starting")
        while let message = try stream.readMessage() {
            try handle(message: message)
        }
        MCPTrace.log("server run loop ended on EOF")
    }

    private func handle(message: [String: Any]) throws {
        let id = message["id"]
        let method = message["method"] as? String
        MCPTrace.log("handling method: \(method ?? "<missing>")")

        do {
            guard let method else {
                throw MCPError.invalidRequest("Missing method")
            }

            switch method {
            case "initialize":
                MCPTrace.log("processing initialize request")
                let requestedVersion = ((message["params"] as? [String: Any])?["protocolVersion"] as? String) ?? "2024-11-05"
                try reply(id: id, result: [
                    "protocolVersion": requestedVersion,
                    "capabilities": [
                        "tools": [:]
                    ],
                    "serverInfo": [
                        "name": "statement-parser-mcp",
                        "version": FileIO.parserVersion,
                    ],
                ])
            case "notifications/initialized":
                MCPTrace.log("received initialized notification")
                break
            case "ping":
                MCPTrace.log("processing ping request")
                try reply(id: id, result: [:])
            case "tools/list":
                MCPTrace.log("processing tools/list request")
                try reply(id: id, result: ["tools": toolHandler.listTools()])
            case "tools/call":
                MCPTrace.log("processing tools/call request")
                guard let params = message["params"] as? [String: Any],
                      let name = params["name"] as? String else {
                    throw MCPError.invalidRequest("Missing tool call params")
                }
                let arguments = (params["arguments"] as? [String: Any]) ?? [:]
                let result = toolHandler.callTool(name: name, arguments: arguments)
                try reply(id: id, result: result.value)
            default:
                throw MCPError.methodNotFound(method)
            }
        } catch {
            MCPTrace.log("error while handling message: \(error.localizedDescription)")
            if id != nil {
                try reply(id: id, error: jsonRPCError(for: error))
            }
        }
    }

    private func reply(id: Any?, result: [String: Any]) throws {
        guard let id else { return }
        MCPTrace.log("replying with result for id \(id)")
        try stream.writeMessage([
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ])
    }

    private func reply(id: Any?, error: [String: Any]) throws {
        guard let id else { return }
        MCPTrace.log("replying with error for id \(id)")
        try stream.writeMessage([
            "jsonrpc": "2.0",
            "id": id,
            "error": error,
        ])
    }

    private func jsonRPCError(for error: Error) -> [String: Any] {
        if let error = error as? MCPError {
            switch error {
            case .invalidRequest(let message):
                return ["code": -32600, "message": message]
            case .methodNotFound(let method):
                return ["code": -32601, "message": "Method not found: \(method)"]
            }
        }
        return ["code": -32000, "message": error.localizedDescription]
    }
}

extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

public enum StatementParserMCPApp {
    public static func main() -> Int32 {
        do {
            MCPTrace.log("application starting")
            let server = MCPServer(
                stream: MCPMessageStream(),
                toolHandler: MCPToolHandler(defaultOutDir: URL(fileURLWithPath: "output").path)
            )
            try server.run()
            MCPTrace.log("application exiting cleanly")
            return 0
        } catch {
            MCPTrace.log("application exiting with error: \(error.localizedDescription)")
            FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
