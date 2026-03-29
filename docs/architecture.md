# Architecture

## Overview

This project is a local macOS Swift parser toolkit with three entrypoints:
- `statement-parser` for direct CLI use
- `statement-parser-mcp` for external AI clients or local agent use over stdio MCP
- `statement-parser-agent` for an in-repo agent runner

The live system keeps parsing deterministic:
- Apple Vision handles OCR
- Swift code detects the statement period and transaction section
- Swift code extracts and validates transactions
- JSON, CSV, and debug artifacts are written locally

The repository still contains legacy Ollama-related code, but it is not part of the active parse path.

For implementation contract details, see [spec.md](./spec.md).
For rationale and tradeoffs, see [decision.md](./decision.md).

## System Shape

- Primary runtime: Swift Package Manager executables on macOS
- OCR engine: Apple Vision
- PDF rendering: PDFKit plus AppKit/CoreGraphics
- Parser core: shared Swift library in `Sources/StatementParserCLI/`
- CLI surface: `statement-parser`
- MCP surface: `statement-parser-mcp`
- Agent surface: `statement-parser-agent`
- Output boundary: local JSON, CSV, and debug artifacts

## Component Roles

### `statement-parser`

The standalone CLI runs the deterministic parse pipeline directly on one input file at a time.

### `statement-parser-mcp`

The MCP server exposes parser tools over stdio. It calls the same Swift parser service layer as the CLI and does not introduce a second extraction path.

### `statement-parser-agent`

The local agent runner maintains a chat loop, calls the MCP server over stdio when available, and uses a chat-completions model host only for orchestration and summaries. Parsing and validation still flow through the same deterministic Swift services.

## Runtime Flow

At a high level, the active parse flow is:

1. Load one input file.
2. Render PDF pages if needed.
3. Run Apple Vision OCR.
4. Detect the statement period.
5. Detect the transaction section bounds.
6. Extract candidate rows deterministically.
7. Build transaction records.
8. Validate normalized output.
9. Write JSON, CSV, and debug artifacts.

The MCP and agent surfaces reuse this same pipeline through shared services.

## Trust Boundaries

- Deterministic trust boundary: OCR normalization, section detection, row extraction, record building, and validation in Swift
- Model usage boundary: orchestration, tool selection, and summaries only
- Data boundary: statement content and parse artifacts remain local unless a user intentionally routes them elsewhere

## MCP And Agent Notes

- The MCP server is intended for local stdio clients.
- The agent runner is validated with LM Studio as the model host.
- The agent client targets an OpenAI-compatible chat-completions API, so other compatible endpoints may work, but LM Studio is the documented path.
- Transport compatibility details and product-surface contracts live in [spec.md](./spec.md).

## Mermaid Sequence Diagram

```mermaid
sequenceDiagram
    participant User
    participant CLI as Swift CLI
    participant PDF as PDF Renderer
    participant OCR as Apple Vision
    participant Period as "Statement Period Detector"
    participant Detect as Section Detector
    participant Rows as Row Extractor
    participant Validate as Validator
    participant Export as CSV/Debug Writer

    User->>CLI: parse statement PDF/image
    CLI->>PDF: render PDF pages if needed
    PDF-->>CLI: page images
    CLI->>OCR: recognize text per page
    OCR-->>CLI: OCR pages
    CLI->>Period: parse statement period or filename fallback
    Period-->>CLI: normalized period metadata
    CLI->>Detect: find transaction section bounds
    Detect-->>CLI: bounded transaction text
    CLI->>Rows: extract candidate rows
    Rows-->>CLI: candidate rows
    CLI->>Validate: normalize and validate records
    Validate-->>CLI: validated transactions
    CLI->>Export: write JSON, CSV, debug artifacts
    Export-->>User: output paths and artifacts
```
