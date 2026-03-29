import Foundation

enum AgentCommand: Equatable {
    case chat
    case run
}

struct AgentRunOptions {
    let command: AgentCommand
    let model: String
    let lmStudioBaseURL: String
    let outDir: String
    let paths: [String]
    let prompt: String?
    let allowedTools: Set<String>
    let maxToolRoundsPerTurn: Int
    let temperature: Double
    let mcpExecutablePath: String?
    let requireMCP: Bool
}

enum AgentToolBackend: String {
    case mcp = "MCP"
    case directFallback = "direct fallback"
}

struct AgentToolCall: Equatable {
    let id: String
    let name: String
    let argumentsJSON: String
}

struct AgentConversationMessage: Equatable {
    let role: String
    let content: String?
    let name: String?
    let toolCallID: String?
    let toolCalls: [AgentToolCall]

    init(
        role: String,
        content: String? = nil,
        name: String? = nil,
        toolCallID: String? = nil,
        toolCalls: [AgentToolCall] = []
    ) {
        self.role = role
        self.content = content
        self.name = name
        self.toolCallID = toolCallID
        self.toolCalls = toolCalls
    }

    var jsonObject: [String: Any] {
        var object: [String: Any] = ["role": role]
        if let content {
            object["content"] = content
        } else if role != "assistant" || toolCalls.isEmpty {
            object["content"] = ""
        }
        if let name {
            object["name"] = name
        }
        if let toolCallID {
            object["tool_call_id"] = toolCallID
        }
        if !toolCalls.isEmpty {
            object["tool_calls"] = toolCalls.map { toolCall in
                [
                    "id": toolCall.id,
                    "type": "function",
                    "function": [
                        "name": toolCall.name,
                        "arguments": toolCall.argumentsJSON,
                    ],
                ]
            }
        }
        return object
    }
}

struct AgentToolDescriptor: Equatable {
    let name: String
    let description: String
    let inputSchema: [String: Any]

    var modelToolDefinition: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": name,
                "description": description,
                "parameters": inputSchema,
            ],
        ]
    }

    static func == (lhs: AgentToolDescriptor, rhs: AgentToolDescriptor) -> Bool {
        lhs.name == rhs.name && lhs.description == rhs.description
    }
}

struct AgentModelReply: Equatable {
    let content: String
    let toolCalls: [AgentToolCall]
}

struct AgentToolResult {
    let contentText: String
    let structuredContent: [String: Any]?
    let isError: Bool

    var modelVisibleText: String {
        if let structuredContent {
            return AgentJSON.prettyString(from: structuredContent) ?? contentText
        }
        return contentText
    }
}

protocol HTTPTransport {
    func send(request: URLRequest) throws -> (Data, HTTPURLResponse)
}

struct URLSessionHTTPTransport: HTTPTransport {
    func send(request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<(Data, HTTPURLResponse), Error>?

        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                result = .failure(error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse else {
                result = .failure(CLIError(message: "LM Studio response was not HTTP"))
                return
            }
            result = .success((data ?? Data(), httpResponse))
        }.resume()

        semaphore.wait()
        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        case .none:
            throw CLIError(message: "LM Studio request did not complete")
        }
    }
}

protocol AgentModelClientProtocol {
    func complete(
        model: String,
        messages: [AgentConversationMessage],
        tools: [AgentToolDescriptor],
        temperature: Double
    ) throws -> AgentModelReply
}

struct LocalChatModelClient: AgentModelClientProtocol {
    let baseURL: String
    let transport: any HTTPTransport

    init(baseURL: String, transport: any HTTPTransport = URLSessionHTTPTransport()) {
        self.baseURL = baseURL
        self.transport = transport
    }

    func complete(
        model: String,
        messages: [AgentConversationMessage],
        tools: [AgentToolDescriptor],
        temperature: Double
    ) throws -> AgentModelReply {
        guard let endpoint = resolvedChatCompletionsURL() else {
            throw CLIError(message: "Invalid LM Studio base URL: \(baseURL)")
        }

        let body: [String: Any] = [
            "model": model,
            "messages": messages.map(\.jsonObject),
            "tools": tools.map(\.modelToolDefinition),
            "tool_choice": "auto",
            "temperature": temperature,
            "stream": false,
        ]

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        let (data, response) = try transport.send(request: request)
        guard (200..<300).contains(response.statusCode) else {
            let message = String(data: data, encoding: .utf8) ?? "HTTP \(response.statusCode)"
            throw CLIError(message: "LM Studio request failed: \(message)")
        }

        let json = try AgentJSON.object(from: data)
        guard let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any] else {
            throw CLIError(message: "LM Studio response did not include a chat message")
        }

        let content = AgentJSON.messageContent(from: message)
        let toolCalls = (message["tool_calls"] as? [[String: Any]] ?? []).compactMap { toolCall -> AgentToolCall? in
            guard let id = toolCall["id"] as? String,
                  let function = toolCall["function"] as? [String: Any],
                  let name = function["name"] as? String,
                  let argumentsJSON = function["arguments"] as? String else {
                return nil
            }
            return AgentToolCall(id: id, name: name, argumentsJSON: argumentsJSON)
        }

        return AgentModelReply(content: content, toolCalls: toolCalls)
    }

    private func resolvedChatCompletionsURL() -> URL? {
        guard let url = URL(string: baseURL) else { return nil }
        if url.path.hasSuffix("/v1") {
            return url.appendingPathComponent("chat").appendingPathComponent("completions")
        }
        if url.path.hasSuffix("/v1/") {
            return url.appendingPathComponent("chat").appendingPathComponent("completions")
        }
        return url.appendingPathComponent("v1").appendingPathComponent("chat").appendingPathComponent("completions")
    }
}

protocol MCPTransport: AnyObject {
    func send(message: [String: Any]) throws
    func readMessage() throws -> [String: Any]?
    func close()
}

final class ProcessMCPTransport: MCPTransport {
    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private var readBuffer = Data()

    init(executablePath: String) throws {
        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: executablePath)
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw CLIError(message: "Failed to start MCP server at \(executablePath): \(error.localizedDescription)")
        }

        self.process = process
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading
    }

    func send(message: [String: Any]) throws {
        let body = try JSONSerialization.data(withJSONObject: message, options: [])
        let header = "Content-Length: \(body.count)\r\n\r\n"
        stdinHandle.write(Data(header.utf8))
        stdinHandle.write(body)
    }

    func readMessage() throws -> [String: Any]? {
        while true {
            if let message = try extractMessageFromBuffer() {
                return message
            }

            let chunk = stdoutHandle.availableData
            if chunk.isEmpty {
                if readBuffer.isEmpty {
                    return nil
                }
                throw CLIError(message: "Unexpected end of MCP output")
            }
            readBuffer.append(chunk)
        }
    }

    func close() {
        try? stdinHandle.close()
        try? stdoutHandle.close()
        try? stderrHandle.close()
        if process.isRunning {
            process.terminate()
        }
    }

    private func extractMessageFromBuffer() throws -> [String: Any]? {
        let separators = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)]
        guard let match = separators.compactMap({ separator -> (Range<Data.Index>, Int)? in
            guard let range = readBuffer.range(of: separator) else { return nil }
            return (range, separator.count)
        }).min(by: { $0.0.lowerBound < $1.0.lowerBound }) else {
            return nil
        }
        let (headerRange, separatorLength) = match

        let headerData = readBuffer.subdata(in: readBuffer.startIndex..<headerRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            throw CLIError(message: "Invalid MCP header encoding")
        }

        var contentLength: Int?
        for line in headerString.components(separatedBy: .newlines) where !line.isEmpty {
            let pieces = line.split(separator: ":", maxSplits: 1).map(String.init)
            if pieces.count == 2, pieces[0].lowercased() == "content-length" {
                contentLength = Int(pieces[1].trimmingCharacters(in: .whitespaces))
            }
        }

        guard let contentLength else {
            throw CLIError(message: "Missing MCP Content-Length header")
        }

        let bodyStart = headerRange.lowerBound + separatorLength
        guard readBuffer.count >= bodyStart + contentLength else {
            return nil
        }

        let body = readBuffer.subdata(in: bodyStart..<(bodyStart + contentLength))
        readBuffer.removeSubrange(0..<(bodyStart + contentLength))
        return try AgentJSON.object(from: body)
    }
}

protocol AgentToolClientProtocol {
    func availableTools() throws -> [AgentToolDescriptor]
    func callTool(named name: String, arguments: [String: Any]) throws -> AgentToolResult
}

final class DirectToolClient: AgentToolClientProtocol {
    private let defaultOutDir: String

    init(defaultOutDir: String) {
        self.defaultOutDir = defaultOutDir
    }

    func availableTools() throws -> [AgentToolDescriptor] {
        [
            AgentToolDescriptor(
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
            ),
            AgentToolDescriptor(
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
            ),
            AgentToolDescriptor(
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
            ),
        ]
    }

    func callTool(named name: String, arguments: [String: Any]) throws -> AgentToolResult {
        switch name {
        case "parse_statements":
            guard let paths = arguments["paths"] as? [String], !paths.isEmpty else {
                throw CLIError(message: "Missing required array argument: paths")
            }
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
                return try structuredResult(from: result, isError: false)
            } catch let error as StrictBatchParseError {
                return try structuredResult(from: error.result, isError: true)
            }
        case "validate_statement_json":
            guard let jsonPath = arguments["json_path"] as? String, !jsonPath.isEmpty else {
                throw CLIError(message: "Missing required string argument: json_path")
            }
            let result = try StatementParserService.validate(jsonPath: jsonPath)
            return try structuredResult(from: result, isError: false)
        case "inspect_parse_artifacts":
            guard let runDir = arguments["run_dir"] as? String, !runDir.isEmpty else {
                throw CLIError(message: "Missing required string argument: run_dir")
            }
            let result = try StatementParserService.inspectArtifacts(runDirectory: runDir)
            return try structuredResult(from: result, isError: false)
        default:
            throw CLIError(message: "Unknown tool: \(name)")
        }
    }

    private func structuredResult<T: Encodable>(from value: T, isError: Bool) throws -> AgentToolResult {
        let data = try JSONEncoder.pretty.encode(value)
        let structuredContent = try AgentJSON.object(from: data)
        return AgentToolResult(
            contentText: String(decoding: data, as: UTF8.self),
            structuredContent: structuredContent,
            isError: isError
        )
    }
}

final class MCPToolClient: AgentToolClientProtocol {
    private let transport: any MCPTransport
    private var nextID = 1
    private var initialized = false
    private var cachedTools: [AgentToolDescriptor]?

    init(transport: any MCPTransport) {
        self.transport = transport
    }

    convenience init(executablePath: String) throws {
        try self.init(transport: ProcessMCPTransport(executablePath: executablePath))
    }

    deinit {
        transport.close()
    }

    func availableTools() throws -> [AgentToolDescriptor] {
        if let cachedTools {
            return cachedTools
        }
        try ensureInitialized()
        let response = try sendRequest(method: "tools/list")
        let result = try requireResult(response)
        let toolObjects = result["tools"] as? [[String: Any]] ?? []
        let tools = toolObjects.compactMap { tool -> AgentToolDescriptor? in
            guard let name = tool["name"] as? String,
                  let description = tool["description"] as? String,
                  let inputSchema = tool["inputSchema"] as? [String: Any] else {
                return nil
            }
            return AgentToolDescriptor(name: name, description: description, inputSchema: inputSchema)
        }
        cachedTools = tools
        return tools
    }

    func callTool(named name: String, arguments: [String: Any]) throws -> AgentToolResult {
        try ensureInitialized()
        let response = try sendRequest(
            method: "tools/call",
            params: [
                "name": name,
                "arguments": arguments,
            ]
        )
        let result = try requireResult(response)

        let contentItems = result["content"] as? [[String: Any]] ?? []
        let contentText = contentItems
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        let structuredContent = result["structuredContent"] as? [String: Any]
        let isError = (result["isError"] as? Bool) ?? false
        return AgentToolResult(contentText: contentText, structuredContent: structuredContent, isError: isError)
    }

    private func ensureInitialized() throws {
        guard !initialized else { return }
        _ = try sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": [
                    "name": "statement-parser-agent",
                    "version": FileIO.parserVersion,
                ],
            ]
        )
        try transport.send(message: [
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ])
        initialized = true
    }

    private func sendRequest(method: String, params: [String: Any] = [:]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        var message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
        ]
        if !params.isEmpty {
            message["params"] = params
        }
        try transport.send(message: message)

        while let response = try readMessageWithTimeout(method: method) {
            if let responseID = response["id"] as? Int, responseID == id {
                return response
            }
        }

        throw CLIError(message: "MCP server closed before replying to \(method)")
    }

    private func readMessageWithTimeout(method: String, timeoutSeconds: TimeInterval = 5) throws -> [String: Any]? {
        let group = DispatchGroup()
        group.enter()

        var output: [String: Any]?
        var outputError: Error?

        DispatchQueue.global().async {
            defer { group.leave() }
            do {
                output = try self.transport.readMessage()
            } catch {
                outputError = error
            }
        }

        switch group.wait(timeout: .now() + timeoutSeconds) {
        case .success:
            if let outputError {
                throw outputError
            }
            return output
        case .timedOut:
            throw CLIError(message: "Timed out waiting for MCP response to \(method). Verify statement-parser-mcp starts correctly.")
        }
    }

    private func requireResult(_ response: [String: Any]) throws -> [String: Any] {
        if let error = response["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? "Unknown MCP error"
            throw CLIError(message: message)
        }
        guard let result = response["result"] as? [String: Any] else {
            throw CLIError(message: "MCP response did not include a result object")
        }
        return result
    }
}

protocol AgentChatSessionProtocol {
    func respond(to userInput: String) throws -> String
}

final class AgentSession: AgentChatSessionProtocol {
    private let options: AgentRunOptions
    private let modelClient: any AgentModelClientProtocol
    private let toolClient: any AgentToolClientProtocol
    private let tools: [AgentToolDescriptor]
    private var messages: [AgentConversationMessage]
    let backend: AgentToolBackend

    init(
        options: AgentRunOptions,
        modelClient: (any AgentModelClientProtocol)? = nil,
        toolClient: (any AgentToolClientProtocol)? = nil
    ) throws {
        self.options = options
        self.modelClient = modelClient ?? LocalChatModelClient(baseURL: options.lmStudioBaseURL)
        let resolved = try AgentSession.resolveToolClientAndTools(from: options, provided: toolClient)
        self.toolClient = resolved.client
        self.tools = resolved.tools.filter { options.allowedTools.contains($0.name) }
        self.backend = resolved.backend
        self.messages = [
            AgentConversationMessage(role: "system", content: AgentPrompts.systemPrompt(outDir: options.outDir))
        ]

        if !options.paths.isEmpty {
            self.messages.append(
                AgentConversationMessage(
                    role: "system",
                    content: AgentPrompts.pathContext(paths: options.paths, outDir: options.outDir)
                )
            )
        }
    }

    func respond(to userInput: String) throws -> String {
        messages.append(AgentConversationMessage(role: "user", content: userInput))

        var remainingToolRounds = options.maxToolRoundsPerTurn
        while true {
            let reply = try modelClient.complete(
                model: options.model,
                messages: messages,
                tools: tools,
                temperature: options.temperature
            )

            if !reply.toolCalls.isEmpty {
                guard remainingToolRounds > 0 else {
                    throw CLIError(message: "Agent exceeded the tool-call limit for one turn")
                }
                remainingToolRounds -= 1
                messages.append(
                    AgentConversationMessage(
                        role: "assistant",
                        content: reply.content.isEmpty ? nil : reply.content,
                        toolCalls: reply.toolCalls
                    )
                )
                for toolCall in reply.toolCalls {
                    let result = try execute(toolCall: toolCall)
                    messages.append(
                        AgentConversationMessage(
                            role: "tool",
                            content: result.modelVisibleText,
                            name: toolCall.name,
                            toolCallID: toolCall.id
                        )
                    )
                }
                continue
            }

            let content = reply.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else {
                throw CLIError(message: "Model response did not include text or tool calls")
            }
            messages.append(AgentConversationMessage(role: "assistant", content: content))
            return content
        }
    }

    private func execute(toolCall: AgentToolCall) throws -> AgentToolResult {
        guard options.allowedTools.contains(toolCall.name) else {
            return AgentToolResult(
                contentText: AgentJSON.prettyString(from: [
                    "error": "Tool not allowed",
                    "tool": toolCall.name,
                ]) ?? "Tool not allowed: \(toolCall.name)",
                structuredContent: nil,
                isError: true
            )
        }

        let argumentsData = Data(toolCall.argumentsJSON.utf8)
        let argumentsObject = try? JSONSerialization.jsonObject(with: argumentsData, options: [])
        guard let arguments = argumentsObject as? [String: Any] else {
            return AgentToolResult(
                contentText: AgentJSON.prettyString(from: [
                    "error": "Malformed JSON tool arguments",
                    "tool": toolCall.name,
                ]) ?? "Malformed JSON tool arguments for \(toolCall.name)",
                structuredContent: nil,
                isError: true
            )
        }

        do {
            return try toolClient.callTool(named: toolCall.name, arguments: arguments)
        } catch {
            return AgentToolResult(
                contentText: AgentJSON.prettyString(from: [
                    "error": error.localizedDescription,
                    "tool": toolCall.name,
                ]) ?? error.localizedDescription,
                structuredContent: nil,
                isError: true
            )
        }
    }

    private static func resolveToolClientAndTools(
        from options: AgentRunOptions,
        provided: (any AgentToolClientProtocol)?
    ) throws -> (client: any AgentToolClientProtocol, tools: [AgentToolDescriptor], backend: AgentToolBackend) {
        if let provided {
            return (provided, try provided.availableTools(), .directFallback)
        }
        do {
            let executablePath = try AgentExecutableResolver.resolveMCPExecutable(explicitPath: options.mcpExecutablePath)
            let client = try MCPToolClient(executablePath: executablePath)
            return (client, try client.availableTools(), .mcp)
        } catch {
            if options.requireMCP {
                throw error
            }
            if let cliError = error as? CLIError,
               cliError.message.contains("Timed out waiting for MCP response") || cliError.message.contains("Could not locate statement-parser-mcp") {
                let client = DirectToolClient(defaultOutDir: options.outDir)
                return (client, try client.availableTools(), .directFallback)
            }
            throw error
        }
    }
}

enum AgentExecutableResolver {
    static func resolveMCPExecutable(explicitPath: String?) throws -> String {
        if let explicitPath {
            let resolved = URL(fileURLWithPath: explicitPath).path
            guard FileManager.default.isExecutableFile(atPath: resolved) else {
                throw CLIError(message: "MCP executable is not runnable: \(resolved)")
            }
            return resolved
        }

        let currentExecutable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let sibling = currentExecutable.deletingLastPathComponent().appendingPathComponent("statement-parser-mcp").path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }

        let repoBuild = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/debug/statement-parser-mcp").path
        if FileManager.default.isExecutableFile(atPath: repoBuild) {
            return repoBuild
        }

        throw CLIError(message: "Could not locate statement-parser-mcp. Pass --mcp-executable explicitly.")
    }
}

enum AgentPrompts {
    static let defaultAllowedTools: Set<String> = [
        "parse_statements",
        "validate_statement_json",
        "inspect_parse_artifacts",
    ]

    static func systemPrompt(outDir: String) -> String {
        """
        You are a local agent for the BMO credit card statement parser in this repository.

        Rules:
        - The parser is deterministic and local. Do not claim an LLM extracted the transactions.
        - This toolchain is specific to the BMO statement family in this repo. Do not describe it as a generic bank parser.
        - Statement data is sensitive. By default, summarize only counts, statement periods, card suffixes, failures, and local output paths.
        - Do not quote OCR text, transaction rows, or debug artifact contents unless the user explicitly asks.
        - Prefer parse_statements first when the user provides files to parse.
        - Use inspect_parse_artifacts for follow-up explanation or failure diagnosis before speculating.
        - Use validate_statement_json only when the user asks for validation or when checking suspicious output.
        - Keep responses concise and practical.
        - The preferred output directory is \(outDir).
        """
    }

    static func pathContext(paths: [String], outDir: String) -> String {
        let formattedPaths = paths.map { "- \($0)" }.joined(separator: "\n")
        return """
        When it helps, these local statement paths are already in scope:
        \(formattedPaths)

        Unless the user says otherwise, use out_dir = \(outDir) when calling parse_statements.
        """
    }

    static func defaultRunPrompt(paths: [String], outDir: String) -> String {
        let formattedPaths = paths.map { "- \($0)" }.joined(separator: "\n")
        return """
        Parse the provided local BMO statement files and summarize the result at a high level.

        File paths:
        \(formattedPaths)

        Use out_dir = \(outDir).
        Report:
        - how many statements succeeded or failed
        - total transaction counts
        - statement period and card suffix for each successful parse when available
        - combined CSV and debug/artifact paths

        Do not include OCR text or transaction rows unless explicitly requested.
        """
    }
}

enum AgentJSON {
    static func object(from data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dictionary = object as? [String: Any] else {
            throw CLIError(message: "Expected a JSON object")
        }
        return dictionary
    }

    static func prettyString(from object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    static func messageContent(from message: [String: Any]) -> String {
        if let content = message["content"] as? String {
            return content
        }
        if let contentBlocks = message["content"] as? [[String: Any]] {
            return contentBlocks
                .compactMap { block in
                    if let text = block["text"] as? String {
                        return text
                    }
                    if let nested = block["text"] as? [String: Any] {
                        return nested["value"] as? String
                    }
                    return nil
                }
                .joined(separator: "\n")
        }
        return ""
    }
}
