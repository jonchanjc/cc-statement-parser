import Foundation

struct StatementParserAgentCLIExecutor {
    let sessionFactory: (AgentRunOptions) throws -> any AgentChatSessionProtocol

    init(sessionFactory: @escaping (AgentRunOptions) throws -> any AgentChatSessionProtocol = { try AgentSession(options: $0) }) {
        self.sessionFactory = sessionFactory
    }

    func run(arguments: [String]) throws -> [String] {
        let options = try Self.parse(arguments: arguments)
        switch options.command {
        case .run:
            let session = try sessionFactory(options)
            let userPrompt = options.prompt ?? AgentPrompts.defaultRunPrompt(paths: options.paths, outDir: options.outDir)
            var lines = [String]()
            if let typedSession = session as? AgentSession {
                lines.append("Tool backend: \(typedSession.backend.rawValue)")
            }
            lines.append(contentsOf: try session.respond(to: userPrompt)
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init))
            return lines
        case .chat:
            throw CLIError(message: "Interactive chat mode must be launched through the app entrypoint")
        }
    }

    static func parse(arguments: [String]) throws -> AgentRunOptions {
        guard let commandToken = arguments.first else {
            throw CLIError(message: usage)
        }

        switch commandToken {
        case "run":
            return try parseRunOptions(Array(arguments.dropFirst()))
        case "chat":
            return try parseChatOptions(Array(arguments.dropFirst()))
        default:
            throw CLIError(message: usage)
        }
    }

    static let usage = """
    Usage:
      statement-parser-agent chat --model <model-id> [--lmstudio-base-url <url>] [--out <dir>] [--mcp-executable <path>] [--require-mcp] [paths...]
      statement-parser-agent run <paths...> --out <dir> [--prompt <text>] --model <model-id> [--lmstudio-base-url <url>] [--mcp-executable <path>] [--require-mcp]
    """

    private static func parseRunOptions(_ args: [String]) throws -> AgentRunOptions {
        var paths = [String]()
        var outDir: String?
        var prompt: String?
        var model: String?
        var baseURL = "http://127.0.0.1:1234"
        var mcpExecutablePath: String?
        var requireMCP = false

        var index = 0
        while index < args.count {
            let token = args[index]
            switch token {
            case "--out":
                index += 1
                guard index < args.count else { throw CLIError(message: "--out requires a value") }
                outDir = URL(fileURLWithPath: args[index]).path
            case "--prompt":
                index += 1
                guard index < args.count else { throw CLIError(message: "--prompt requires a value") }
                prompt = args[index]
            case "--model":
                index += 1
                guard index < args.count else { throw CLIError(message: "--model requires a value") }
                model = args[index]
            case "--lmstudio-base-url":
                index += 1
                guard index < args.count else { throw CLIError(message: "--lmstudio-base-url requires a value") }
                baseURL = args[index]
            case "--mcp-executable":
                index += 1
                guard index < args.count else { throw CLIError(message: "--mcp-executable requires a value") }
                mcpExecutablePath = URL(fileURLWithPath: args[index]).path
            case "--require-mcp":
                requireMCP = true
            default:
                if token.hasPrefix("--") {
                    throw CLIError(message: "Unknown argument: \(token)")
                }
                paths.append(URL(fileURLWithPath: token).path)
            }
            index += 1
        }

        guard !paths.isEmpty else {
            throw CLIError(message: "run requires at least one input path")
        }
        guard let outDir else {
            throw CLIError(message: "--out is required")
        }
        guard let model, !model.isEmpty else {
            throw CLIError(message: "--model is required")
        }

        return AgentRunOptions(
            command: .run,
            model: model,
            lmStudioBaseURL: baseURL,
            outDir: outDir,
            paths: paths,
            prompt: prompt,
            allowedTools: AgentPrompts.defaultAllowedTools,
            maxToolRoundsPerTurn: 8,
            temperature: 0.2,
            mcpExecutablePath: mcpExecutablePath,
            requireMCP: requireMCP
        )
    }

    private static func parseChatOptions(_ args: [String]) throws -> AgentRunOptions {
        var paths = [String]()
        var outDir = URL(fileURLWithPath: "output").path
        var model: String?
        var baseURL = "http://127.0.0.1:1234"
        var mcpExecutablePath: String?
        var requireMCP = false

        var index = 0
        while index < args.count {
            let token = args[index]
            switch token {
            case "--out":
                index += 1
                guard index < args.count else { throw CLIError(message: "--out requires a value") }
                outDir = URL(fileURLWithPath: args[index]).path
            case "--model":
                index += 1
                guard index < args.count else { throw CLIError(message: "--model requires a value") }
                model = args[index]
            case "--lmstudio-base-url":
                index += 1
                guard index < args.count else { throw CLIError(message: "--lmstudio-base-url requires a value") }
                baseURL = args[index]
            case "--mcp-executable":
                index += 1
                guard index < args.count else { throw CLIError(message: "--mcp-executable requires a value") }
                mcpExecutablePath = URL(fileURLWithPath: args[index]).path
            case "--require-mcp":
                requireMCP = true
            default:
                if token.hasPrefix("--") {
                    throw CLIError(message: "Unknown argument: \(token)")
                }
                paths.append(URL(fileURLWithPath: token).path)
            }
            index += 1
        }

        guard let model, !model.isEmpty else {
            throw CLIError(message: "--model is required")
        }

        return AgentRunOptions(
            command: .chat,
            model: model,
            lmStudioBaseURL: baseURL,
            outDir: outDir,
            paths: paths,
            prompt: nil,
            allowedTools: AgentPrompts.defaultAllowedTools,
            maxToolRoundsPerTurn: 8,
            temperature: 0.2,
            mcpExecutablePath: mcpExecutablePath,
            requireMCP: requireMCP
        )
    }
}

public enum StatementParserAgentApp {
    public static func main(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Int32 {
        do {
            let options = try StatementParserAgentCLIExecutor.parse(arguments: arguments)
            switch options.command {
            case .run:
                let lines = try StatementParserAgentCLIExecutor().run(arguments: arguments)
                for line in lines {
                    print(line)
                }
            case .chat:
                try runInteractiveChat(options: options)
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private static func runInteractiveChat(options: AgentRunOptions) throws {
        print("Starting interactive statement-parser agent...")
        let session = try AgentSession(options: options)
        print("Tool backend: \(session.backend.rawValue)")
        print("Interactive statement-parser agent ready. Type 'exit' or 'quit' to stop.")
        if !options.paths.isEmpty {
            print("Loaded \(options.paths.count) path(s) into context. Default out dir: \(options.outDir)")
        }

        while true {
            print("> ", terminator: "")
            guard let line = readLine() else {
                break
            }

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                continue
            }
            if ["exit", "quit"].contains(trimmed.lowercased()) {
                break
            }

            let response = try session.respond(to: trimmed)
            print(response)
        }
    }
}
