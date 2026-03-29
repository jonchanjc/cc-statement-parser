// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "StatementParserCLI",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "StatementParserCLI",
            targets: ["StatementParserCLI"]
        ),
        .executable(
            name: "statement-parser",
            targets: ["StatementParserCLIExecutable"]
        ),
        .executable(
            name: "statement-parser-mcp",
            targets: ["StatementParserMCP"]
        ),
        .executable(
            name: "statement-parser-agent",
            targets: ["StatementParserAgent"]
        ),
    ],
    targets: [
        .target(
            name: "StatementParserCLI"
        ),
        .executableTarget(
            name: "StatementParserCLIExecutable",
            dependencies: ["StatementParserCLI"]
        ),
        .executableTarget(
            name: "StatementParserMCP",
            dependencies: ["StatementParserCLI"]
        ),
        .executableTarget(
            name: "StatementParserAgent",
            dependencies: ["StatementParserCLI"]
        ),
        .testTarget(
            name: "StatementParserCLITests",
            dependencies: ["StatementParserCLI"]
        ),
    ]
)
