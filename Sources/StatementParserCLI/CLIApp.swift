import Foundation

struct CLIOptions {
    let inputPath: String
    let outDir: String
    let model: String
    let ollamaHost: String?
}

struct StatementParserCLIExecutor {
    let parseAction: (CLIOptions) throws -> ParseRunResult
    let ocrAction: (CLIOptions) throws -> OCRRunResult
    let validateAction: (String) throws -> ValidationCheckResult

    init(
        parseAction: @escaping (CLIOptions) throws -> ParseRunResult = {
            try StatementParserService.parse(inputPath: $0.inputPath, outDir: $0.outDir, model: $0.model)
        },
        ocrAction: @escaping (CLIOptions) throws -> OCRRunResult = {
            try StatementParserService.ocr(inputPath: $0.inputPath, outDir: $0.outDir)
        },
        validateAction: @escaping (String) throws -> ValidationCheckResult = {
            try StatementParserService.validate(jsonPath: $0)
        }
    ) {
        self.parseAction = parseAction
        self.ocrAction = ocrAction
        self.validateAction = validateAction
    }

    func run(arguments: [String]) throws -> [String] {
        guard let command = arguments.first else {
            throw CLIError(message: Self.usage)
        }

        switch command {
        case "parse":
            let cli = try Self.parseArgs(Array(arguments.dropFirst()))
            let result = try parseAction(cli)
            return [
                "Validated JSON: \(result.artifacts.validatedJSONPath)",
                "CSV: \(result.artifacts.transactionsCSVPath)",
                "Debug: \(result.artifacts.runDirectory)",
            ]
        case "ocr":
            let cli = try Self.parseArgs(Array(arguments.dropFirst()), includeNetwork: false)
            let result = try ocrAction(cli)
            return ["OCR artifacts: \(result.artifacts.runDirectory)"]
        case "validate":
            guard arguments.count == 2 else {
                throw CLIError(message: "Usage: statement-parser validate <json-path>")
            }
            let path = URL(fileURLWithPath: arguments[1]).path
            let result = try validateAction(path)
            return [result.message]
        default:
            throw CLIError(message: Self.usage)
        }
    }

    static let usage = """
    Usage:
      statement-parser parse <input-path> --out <dir>
      statement-parser ocr <input-path> --out <dir>
      statement-parser validate <json-path>
    """

    static func parseArgs(_ args: [String], includeNetwork: Bool = true) throws -> CLIOptions {
        guard let input = args.first else {
            throw CLIError(message: usage)
        }

        var outDir: String?

        var index = 1
        while index < args.count {
            switch args[index] {
            case "--out":
                index += 1
                guard index < args.count else { throw CLIError(message: "--out requires a value") }
                outDir = args[index]
            case "--model":
                if includeNetwork {
                    index += 1
                    guard index < args.count else { throw CLIError(message: "--model requires a value") }
                }
            case "--ollama-host":
                if includeNetwork {
                    index += 1
                    guard index < args.count else { throw CLIError(message: "--ollama-host requires a value") }
                }
            default:
                throw CLIError(message: "Unknown argument: \(args[index])")
            }
            index += 1
        }

        guard let outDir else {
            throw CLIError(message: "--out is required")
        }

        return CLIOptions(
            inputPath: URL(fileURLWithPath: input).path,
            outDir: URL(fileURLWithPath: outDir).path,
            model: "deterministic-parser",
            ollamaHost: nil
        )
    }
}

public enum StatementParserCLIApp {
    public static func main(arguments: [String] = Array(CommandLine.arguments.dropFirst())) -> Int32 {
        do {
            let lines = try StatementParserCLIExecutor().run(arguments: arguments)
            for line in lines {
                print(line)
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Error: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
