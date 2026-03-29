# OCR LLM CC Statement

Local macOS toolkit for parsing BMO credit card statement PDFs or images into validated JSON and CSV.

This repository can be used in three ways:
- as a standalone CLI parser with deterministic local extraction
- as an MCP server that exposes parser tools to external AI clients
- as a local agent runner that uses a chat model for orchestration while keeping parsing deterministic

The current implementation is a deterministic Swift pipeline:
- Apple Vision OCR
- statement period detection
- transaction section detection
- Swift row extraction and validation
- CSV and debug artifact export

The current parser logic and tests are specific to the BMO statement layout represented by the sample inputs and fixtures in this repo. Other banks or unrelated statement formats are out of scope unless explicitly added.

## Requirements

- macOS 13 or newer
- Swift 6 toolchain with Apple platform frameworks available

## Build

Build the executable with Swift Package Manager:

```bash
swift build
```

Run it without installing:

```bash
swift run statement-parser
```

## Commands

The CLI supports three commands:

```text
statement-parser parse <input-path> --out <dir>
statement-parser ocr <input-path> --out <dir>
statement-parser validate <json-path>
```

The package also includes an MCP server executable for external AI clients or local agent use:

```text
statement-parser-mcp
```

The package also includes a local agent runner executable:

```text
statement-parser-agent
```

The MCP server currently exposes three tools:
- `parse_statements`
- `validate_statement_json`
- `inspect_parse_artifacts`

Tool behavior:
- `parse_statements` accepts one or more local statement file paths, writes the normal per-statement debug artifacts, and writes a combined batch CSV under `output/batches/`
- `validate_statement_json` validates an existing canonical JSON file such as `validated-output.json`
- `inspect_parse_artifacts` returns the key paths and summary metadata for an existing parse run directory

Supported input types:
- `.pdf`
- `.png`
- `.jpg`
- `.jpeg`
- `.tif`
- `.tiff`

## Parse a Statement

Run the full pipeline on a statement PDF or image:

```bash
swift run statement-parser parse "samples/January 6, 2025.pdf" --out output
```

On success, the command prints the paths to:
- `validated-output.json`
- `transactions.csv`
- the debug run directory

What `parse` does:
- reads the input file
- renders PDF pages to images when needed
- runs Apple Vision OCR
- detects the statement period
- locates the transaction section starting at `Transactions since your last statement`
- stops at `Total for card number XXXX XXXX XXXX ####`
- extracts candidate rows deterministically
- validates normalized transactions
- writes JSON, CSV, and debug artifacts

## OCR Only

Run OCR without transaction parsing:

```bash
swift run statement-parser ocr "samples/January 6, 2025.pdf" --out output
```

This writes:
- per-page OCR text files
- rendered page PNGs for PDF input
- `normalized-ocr.txt`

Use this when you want to inspect OCR quality before debugging parsing behavior.

## Validate Existing JSON

Validate a previously generated canonical JSON file:

```bash
swift run statement-parser validate output/debug/<run-directory>/validated-output.json
```

On success, the CLI prints:

```text
Validation OK: <json-path>
```

## Output Layout

Using `--out output` creates:

```text
output/
  csv/
    <timestamp>-<input-slug>.csv
  batches/
    <timestamp>-batch/
      <combined-name>.csv
      manifest.json
      summary.json
  debug/
    <timestamp>-<input-slug>/
      manifest.json
      normalized-ocr.txt
      section-detection.json
      extracted-rows.json
      validated-output.json
      rejections.json
      transactions.csv
      ocr-pages/
      rendered-pages/
```

Notes:
- `rendered-pages/` is populated for PDF inputs
- `transactions.csv` is written both inside the run directory and as a timestamped file in `output/csv/`
- batch runs keep the combined CSV under `output/batches/<timestamp>-batch/`
- `rejections.json` contains rows that failed validation

## MCP Usage

Build the binaries:

```bash
swift build
```

Run the MCP server directly over stdio:

```bash
.build/debug/statement-parser-mcp
```

The MCP server uses the same Swift parser service layer as the standalone CLI. It does not introduce a second extraction path.

Example Codex configuration:

```toml
[mcp_servers.statementParser]
command = "/absolute/path/to/bmo-statement-parser/.build/debug/statement-parser-mcp"
```

Example agent-oriented use:
- parse one file and inspect the generated `validated-output.json`
- parse multiple files and read the combined CSV from `output/batches/`
- inspect an existing run directory when debugging OCR or row extraction

External-client compatibility notes:
- validated path: MCP clients that launch a local stdio server process
- LM Studio compatibility: the MCP server now accepts both standard `Content-Length` framing and LM Studio's newline-delimited JSON startup framing
- privacy posture: tools operate on local file paths and return structured summaries and artifact paths

## Agent Usage

The local agent runner keeps the parser deterministic and uses a chat model only for orchestration and summaries. It talks to the same `statement-parser-mcp` server over stdio that external agents use.

When the local MCP stdio bridge is unavailable in a given environment, the in-repo agent runner can fall back to the same parser service layer directly so local usage still works.

Model-host notes:
- validated path: LM Studio running a local OpenAI-compatible chat-completions endpoint
- likely compatible: other OpenAI-compatible chat-completions endpoints reachable through `--lmstudio-base-url`
- not part of the parse trust boundary: the model never performs extraction or validation

### 1. Start LM Studio's local server

In LM Studio:
- load a small instruction/chat model you want to use for orchestration
- enable the local server
- confirm the OpenAI-compatible endpoint is reachable, usually at `http://127.0.0.1:1234`

Recommended model class for orchestration:
- small instruction-tuned chat model in the 3B to 8B range
- use it for tool calling and summaries only, not extraction

If you want to point the agent at another OpenAI-compatible endpoint, pass its base URL with `--lmstudio-base-url`. LM Studio is the tested configuration in this repository.

### 2. Build the binaries

```bash
swift build
```

### 3. Run a single-shot agent task

```bash
swift run statement-parser-agent run "samples/January 6, 2025.pdf" --out output --model qwen2.5-7b-instruct
```

Optional flags:
- `--prompt <text>` to override the default parse-and-summarize task
- `--lmstudio-base-url <url>` when LM Studio is not using `http://127.0.0.1:1234`
- `--mcp-executable <path>` to point at a specific `statement-parser-mcp` binary

Default run behavior:
- asks the model to parse the provided files with `parse_statements`
- keeps summaries high-level by default
- reports counts, statement periods, card suffixes, and output paths

### 4. Start an interactive local chat

```bash
swift run statement-parser-agent chat --model qwen2.5-7b-instruct --out output
```

You can also preload paths into chat context:

```bash
swift run statement-parser-agent chat --model qwen2.5-7b-instruct --out output "samples/January 6, 2025.pdf"
```

The chat agent:
- prefers `parse_statements` first when files are provided
- uses `inspect_parse_artifacts` for follow-up diagnosis
- avoids quoting OCR text or transaction rows unless you explicitly ask

## How Dates Are Resolved

The parser prefers to detect the statement period from page 1 OCR, for example:

```text
Statement period Aug. 7, 2025 - Sep. 6, 2025
```

If that is missing, it falls back to a parseable date or year in the input filename. Transaction row dates without a year are normalized against that resolved statement period.

## Project Layout

- `Sources/StatementParserCLI/` contains the shared Swift parser and MCP implementation
- `Sources/StatementParserCLIExecutable/` contains the `statement-parser` CLI entrypoint
- `Sources/StatementParserMCP/` contains the `statement-parser-mcp` entrypoint
- `Sources/StatementParserAgent/` contains the `statement-parser-agent` entrypoint
- `Tests/StatementParserCLITests/` contains parser and validation tests
- `docs/` contains the architecture, decision record, and implementation spec
- `samples/` contains sample statement inputs
- `output/` is the default location for generated artifacts

## Notes

- The active parser is local and deterministic. It does not require Ollama to run.
- The repo still contains `Ollama.swift` and `Modelfile` from an earlier direction, but they are not part of the current parse path.
- The MCP server is also local-only and exposes this BMO-specific parser to agents over stdio.
- The local agent runner is LM Studio-first and uses the model only for orchestration and summaries, not for statement extraction.
