import Foundation
import XCTest
@testable import StatementParserCLI

final class AgentTests: XCTestCase {
    func testAgentCLIParsesRunArguments() throws {
        let options = try StatementParserAgentCLIExecutor.parse(arguments: [
            "run",
            "samples/one.pdf",
            "samples/two.png",
            "--out", "output",
            "--prompt", "Parse these",
            "--model", "qwen2.5-7b-instruct",
            "--lmstudio-base-url", "http://127.0.0.1:9999",
            "--mcp-executable", ".build/debug/statement-parser-mcp",
        ])

        XCTAssertEqual(options.command, .run)
        XCTAssertEqual(options.paths.count, 2)
        XCTAssertEqual(options.outDir, URL(fileURLWithPath: "output").path)
        XCTAssertEqual(options.prompt, "Parse these")
        XCTAssertEqual(options.model, "qwen2.5-7b-instruct")
        XCTAssertEqual(options.lmStudioBaseURL, "http://127.0.0.1:9999")
        XCTAssertEqual(options.mcpExecutablePath, URL(fileURLWithPath: ".build/debug/statement-parser-mcp").path)
        XCTAssertFalse(options.requireMCP)
    }

    func testAgentCLIParsesChatArgumentsWithDefaults() throws {
        let options = try StatementParserAgentCLIExecutor.parse(arguments: [
            "chat",
            "--model", "phi-4-mini",
            "samples/one.pdf",
        ])

        XCTAssertEqual(options.command, .chat)
        XCTAssertEqual(options.model, "phi-4-mini")
        XCTAssertEqual(options.outDir, URL(fileURLWithPath: "output").path)
        XCTAssertEqual(options.paths, [URL(fileURLWithPath: "samples/one.pdf").path])
        XCTAssertEqual(options.lmStudioBaseURL, "http://127.0.0.1:1234")
        XCTAssertFalse(options.requireMCP)
    }

    func testAgentCLIParsesRequireMCPFlag() throws {
        let options = try StatementParserAgentCLIExecutor.parse(arguments: [
            "chat",
            "--model", "phi-4-mini",
            "--require-mcp",
        ])

        XCTAssertTrue(options.requireMCP)
    }

    func testLocalChatModelClientUsesOpenAICompatibleRequestAndDecodesToolCalls() throws {
        let transport = FakeHTTPTransport(
            statusCode: 200,
            responseObject: [
                "choices": [
                    [
                        "message": [
                            "content": "Working on it",
                            "tool_calls": [
                                [
                                    "id": "call-1",
                                    "type": "function",
                                    "function": [
                                        "name": "parse_statements",
                                        "arguments": #"{"paths":["/tmp/a.pdf"],"out_dir":"/tmp/out"}"#,
                                    ],
                                ]
                            ],
                        ]
                    ]
                ]
            ]
        )

        let client = LocalChatModelClient(baseURL: "http://127.0.0.1:1234", transport: transport)
        let reply = try client.complete(
            model: "phi-4-mini",
            messages: [
                AgentConversationMessage(role: "system", content: "system"),
                AgentConversationMessage(role: "user", content: "parse the file"),
            ],
            tools: [
                AgentToolDescriptor(
                    name: "parse_statements",
                    description: "Parse files",
                    inputSchema: ["type": "object"]
                )
            ],
            temperature: 0.2
        )

        XCTAssertEqual(reply.content, "Working on it")
        XCTAssertEqual(reply.toolCalls, [
            AgentToolCall(
                id: "call-1",
                name: "parse_statements",
                argumentsJSON: #"{"paths":["/tmp/a.pdf"],"out_dir":"/tmp/out"}"#
            )
        ])

        let request = try XCTUnwrap(transport.capturedRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:1234/v1/chat/completions")
        let body = try XCTUnwrap(request.httpBody)
        let object = try AgentJSON.object(from: body)
        XCTAssertEqual(object["model"] as? String, "phi-4-mini")
        XCTAssertEqual(object["tool_choice"] as? String, "auto")
        XCTAssertEqual((object["messages"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((object["tools"] as? [[String: Any]])?.count, 1)
    }

    func testMCPToolClientInitializesListsAndCallsTools() throws {
        let transport = FakeMCPTransport(responses: [
            [
                "jsonrpc": "2.0",
                "id": 1,
                "result": [
                    "protocolVersion": "2024-11-05",
                ],
            ],
            [
                "jsonrpc": "2.0",
                "id": 2,
                "result": [
                    "tools": [
                        [
                            "name": "parse_statements",
                            "description": "Parse local statements",
                            "inputSchema": ["type": "object"],
                        ]
                    ]
                ],
            ],
            [
                "jsonrpc": "2.0",
                "id": 3,
                "result": [
                    "content": [
                        [
                            "type": "text",
                            "text": "{\n  \"ok\": true\n}",
                        ]
                    ],
                    "structuredContent": [
                        "ok": true,
                    ],
                    "isError": false,
                ],
            ],
        ])

        let client = MCPToolClient(transport: transport)
        let tools = try client.availableTools()
        let result = try client.callTool(named: "parse_statements", arguments: [
            "paths": ["/tmp/a.pdf"],
            "out_dir": "/tmp/out",
        ])

        XCTAssertEqual(tools.map(\.name), ["parse_statements"])
        XCTAssertEqual(result.structuredContent?["ok"] as? Bool, true)
        XCTAssertEqual(transport.sentMessages.count, 4)
        XCTAssertEqual(transport.sentMessages[0]["method"] as? String, "initialize")
        XCTAssertEqual(transport.sentMessages[1]["method"] as? String, "notifications/initialized")
        XCTAssertEqual(transport.sentMessages[2]["method"] as? String, "tools/list")
        XCTAssertEqual(transport.sentMessages[3]["method"] as? String, "tools/call")
    }

    func testAgentSessionHappyPathCallsParserThenReturnsSummary() throws {
        let model = FakeModelClient(replies: [
            AgentModelReply(
                content: "",
                toolCalls: [
                    AgentToolCall(
                        id: "call-1",
                        name: "parse_statements",
                        argumentsJSON: #"{"paths":["/tmp/a.pdf"],"out_dir":"/tmp/out"}"#
                    )
                ]
            ),
            AgentModelReply(
                content: "Parsed 1 statement successfully. Total transactions: 12. Combined CSV: /tmp/out/batches/run/combined.csv",
                toolCalls: []
            ),
        ])
        let tools = [
            AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
        ]
        let toolClient = FakeToolClient(
            tools: tools,
            results: [
                "parse_statements": AgentToolResult(
                    contentText: "",
                    structuredContent: [
                        "summary": [
                            "requestedCount": 1,
                            "succeededCount": 1,
                            "failedCount": 0,
                            "totalTransactions": 12,
                        ],
                        "artifacts": [
                            "combinedCSVPath": "/tmp/out/batches/run/combined.csv",
                        ],
                    ],
                    isError: false
                )
            ]
        )

        let session = try AgentSession(
            options: makeOptions(paths: ["/tmp/a.pdf"]),
            modelClient: model,
            toolClient: toolClient
        )
        let response = try session.respond(to: AgentPrompts.defaultRunPrompt(paths: ["/tmp/a.pdf"], outDir: "/tmp/out"))

        XCTAssertTrue(response.contains("Parsed 1 statement successfully"))
        XCTAssertEqual(toolClient.calledToolNames, ["parse_statements"])
    }

    func testAgentPromptCarriesPrivacyPosture() {
        let prompt = AgentPrompts.systemPrompt(outDir: "/tmp/out")
        XCTAssertTrue(prompt.contains("Do not quote OCR text"))
        XCTAssertTrue(prompt.contains("Statement data is sensitive"))
        XCTAssertTrue(prompt.contains("BMO statement family"))
    }

    func testAgentSessionHandlesUnknownToolCallWithoutExecutingRealTool() throws {
        let model = FakeModelClient(replies: [
            AgentModelReply(
                content: "",
                toolCalls: [
                    AgentToolCall(id: "call-1", name: "unknown_tool", argumentsJSON: "{}")
                ]
            ),
            AgentModelReply(
                content: "I could not use that tool, so I need a supported parser tool instead.",
                toolCalls: []
            ),
        ])
        let toolClient = FakeToolClient(tools: [
            AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
        ])

        let session = try AgentSession(options: makeOptions(), modelClient: model, toolClient: toolClient)
        let response = try session.respond(to: "Do something unsupported")

        XCTAssertTrue(response.contains("supported parser tool"))
        XCTAssertTrue(toolClient.calledToolNames.isEmpty)
        XCTAssertEqual(model.capturedMessages.last?.last?.role, "tool")
    }

    func testAgentSessionHandlesMalformedToolArguments() throws {
        let model = FakeModelClient(replies: [
            AgentModelReply(
                content: "",
                toolCalls: [
                    AgentToolCall(id: "call-1", name: "parse_statements", argumentsJSON: "{not-json}")
                ]
            ),
            AgentModelReply(
                content: "The tool arguments were malformed, so no parse was attempted.",
                toolCalls: []
            ),
        ])
        let toolClient = FakeToolClient(tools: [
            AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
        ])

        let session = try AgentSession(options: makeOptions(), modelClient: model, toolClient: toolClient)
        let response = try session.respond(to: "parse it")

        XCTAssertTrue(response.contains("malformed"))
        XCTAssertTrue(toolClient.calledToolNames.isEmpty)
    }

    func testAgentSessionStopsAfterTooManyToolRounds() throws {
        let repeatedCall = AgentModelReply(
            content: "",
            toolCalls: [
                AgentToolCall(id: "call-1", name: "parse_statements", argumentsJSON: #"{"paths":["/tmp/a.pdf"],"out_dir":"/tmp/out"}"#)
            ]
        )
        let model = FakeModelClient(replies: Array(repeating: repeatedCall, count: 9))
        let toolClient = FakeToolClient(
            tools: [
                AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
            ],
            results: [
                "parse_statements": AgentToolResult(contentText: "{}", structuredContent: nil, isError: false)
            ]
        )

        let session = try AgentSession(options: makeOptions(), modelClient: model, toolClient: toolClient)

        XCTAssertThrowsError(try session.respond(to: "loop forever")) { error in
            XCTAssertTrue(error.localizedDescription.contains("tool-call limit"))
        }
    }

    func testAgentSessionPropagatesModelFailure() throws {
        let model = ThrowingModelClient(error: CLIError(message: "LM Studio offline"))
        let toolClient = FakeToolClient(tools: [
            AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
        ])
        let session = try AgentSession(options: makeOptions(), modelClient: model, toolClient: toolClient)

        XCTAssertThrowsError(try session.respond(to: "parse it")) { error in
            XCTAssertTrue(error.localizedDescription.contains("LM Studio offline"))
        }
    }

    func testAgentSessionUsesProvidedToolClientAsDirectBackend() throws {
        let model = FakeModelClient(replies: [
            AgentModelReply(content: "Ready", toolCalls: [])
        ])
        let toolClient = FakeToolClient(tools: [
            AgentToolDescriptor(name: "parse_statements", description: "Parse", inputSchema: ["type": "object"])
        ])

        let session = try AgentSession(options: makeOptions(), modelClient: model, toolClient: toolClient)

        XCTAssertEqual(session.backend, .directFallback)
    }

    func testAgentSessionRequireMCPPropagatesBackendFailure() {
        let options = AgentRunOptions(
            command: .chat,
            model: "phi-4-mini",
            lmStudioBaseURL: "http://127.0.0.1:1234",
            outDir: "/tmp/out",
            paths: [],
            prompt: nil,
            allowedTools: AgentPrompts.defaultAllowedTools,
            maxToolRoundsPerTurn: 8,
            temperature: 0.2,
            mcpExecutablePath: "/definitely/missing/statement-parser-mcp",
            requireMCP: true
        )

        XCTAssertThrowsError(try AgentSession(options: options)) { error in
            XCTAssertTrue(error.localizedDescription.contains("MCP executable is not runnable"))
        }
    }

    private func makeOptions(paths: [String] = []) -> AgentRunOptions {
        AgentRunOptions(
            command: .run,
            model: "phi-4-mini",
            lmStudioBaseURL: "http://127.0.0.1:1234",
            outDir: "/tmp/out",
            paths: paths,
            prompt: nil,
            allowedTools: AgentPrompts.defaultAllowedTools,
            maxToolRoundsPerTurn: 8,
            temperature: 0.2,
            mcpExecutablePath: nil,
            requireMCP: false
        )
    }
}

private final class FakeHTTPTransport: HTTPTransport {
    private let statusCode: Int
    private let responseBody: Data
    private(set) var capturedRequest: URLRequest?

    init(statusCode: Int, responseObject: [String: Any]) {
        self.statusCode = statusCode
        self.responseBody = try! JSONSerialization.data(withJSONObject: responseObject, options: [])
    }

    func send(request: URLRequest) throws -> (Data, HTTPURLResponse) {
        capturedRequest = request
        guard let url = request.url else {
            throw CLIError(message: "Missing request URL")
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (responseBody, response)
    }
}

private final class FakeMCPTransport: MCPTransport {
    private var responses: [[String: Any]]
    private(set) var sentMessages = [[String: Any]]()

    init(responses: [[String: Any]]) {
        self.responses = responses
    }

    func send(message: [String: Any]) throws {
        sentMessages.append(message)
    }

    func readMessage() throws -> [String: Any]? {
        guard !responses.isEmpty else { return nil }
        return responses.removeFirst()
    }

    func close() {}
}

private final class FakeModelClient: AgentModelClientProtocol {
    private var replies: [AgentModelReply]
    private(set) var capturedMessages = [[AgentConversationMessage]]()

    init(replies: [AgentModelReply]) {
        self.replies = replies
    }

    func complete(
        model: String,
        messages: [AgentConversationMessage],
        tools: [AgentToolDescriptor],
        temperature: Double
    ) throws -> AgentModelReply {
        capturedMessages.append(messages)
        guard !replies.isEmpty else {
            throw CLIError(message: "No fake replies left")
        }
        return replies.removeFirst()
    }
}

private final class ThrowingModelClient: AgentModelClientProtocol {
    let error: Error

    init(error: Error) {
        self.error = error
    }

    func complete(
        model: String,
        messages: [AgentConversationMessage],
        tools: [AgentToolDescriptor],
        temperature: Double
    ) throws -> AgentModelReply {
        throw error
    }
}

private final class FakeToolClient: AgentToolClientProtocol {
    let tools: [AgentToolDescriptor]
    let results: [String: AgentToolResult]
    private(set) var calledToolNames = [String]()

    init(tools: [AgentToolDescriptor], results: [String: AgentToolResult] = [:]) {
        self.tools = tools
        self.results = results
    }

    func availableTools() throws -> [AgentToolDescriptor] {
        tools
    }

    func callTool(named name: String, arguments: [String: Any]) throws -> AgentToolResult {
        calledToolNames.append(name)
        return results[name] ?? AgentToolResult(contentText: "{}", structuredContent: nil, isError: false)
    }
}
