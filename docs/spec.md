# Specification

## 1. Goal

Build a local macOS command-line parser that reads a BMO credit card statement PDF or image, extracts text with Apple Vision OCR, isolates the transaction section beginning at `Transactions since your last statement`, deterministically parses transaction rows in Swift, validates the normalized output, and writes canonical JSON plus CSV and debug artifacts.

This specification reflects the current v1 implementation contract.

Scope note:
- v1 is designed and tested for the BMO credit card statement family represented in this repository
- generic support for other banks or unrelated statement layouts is out of scope

## 2. Non-Goals

- Generic support for unrelated bank statement formats
- Cross-platform OCR support
- GUI application support
- Category prediction, merchant cleanup, or reconciliation
- Guessing missing values from context beyond the deterministic rules in this document
- Requiring a networked LLM for the parse path

## 3. Supported Inputs

Supported file types:
- PDF
- PNG
- JPEG
- JPG
- TIFF

Input behavior:
- the CLI accepts exactly one input file per invocation
- the input path may be absolute or relative
- output metadata must record the resolved absolute input path

## 4. CLI Contract

### 4.1 Commands

The executable name is `statement-parser`.

Supported commands:

```text
statement-parser parse <input-path> --out <dir>
statement-parser ocr <input-path> --out <dir>
statement-parser validate <json-path>
```

Notes:
- `parse` currently accepts `--model` and `--ollama-host` syntactically, but the active implementation ignores them and uses deterministic parsing
- `ocr` rejects network-related flags

Additional executables shipped in this package:

```text
statement-parser-mcp
statement-parser-agent
```

### 4.2 Command Behavior

`parse`
- runs the full local pipeline
- writes debug artifacts under `<out>/debug/<timestamp>-<input-slug>/`
- writes canonical validated JSON to `validated-output.json`
- writes `rejections.json`
- writes row extraction evidence to `extracted-rows.json`
- writes `transactions.csv` inside the run directory and also copies a timestamped CSV into `<out>/csv/`

`ocr`
- runs only input loading, page rendering, and OCR
- writes OCR artifacts only
- writes `normalized-ocr.txt`
- does not run section detection, row extraction, or validation

`validate`
- reads a canonical JSON file
- validates it against the schema and rule set in this spec
- exits non-zero on any validation failure

`statement-parser-mcp`
- runs a local MCP stdio server
- exposes parser tools backed by the same Swift service layer used by `statement-parser`
- does not introduce a separate extraction implementation

`statement-parser-agent`
- runs a local chat-oriented agent surface
- uses a chat-completions model host for orchestration and summaries
- routes parsing and validation through MCP or the same shared Swift services

### 4.3 Exit Codes

`0`
- successful parse with validated JSON and CSV written
- successful OCR-only run
- successful validation-only run

Non-zero
- unsupported input type
- input file missing
- OCR failure
- missing transaction section start marker
- missing transaction section stop marker
- missing deterministic statement period source
- candidate row missing posting date
- candidate row missing amount
- no valid transactions produced
- canonical JSON validation failure

## 4.4 MCP Tool Contract

The `statement-parser-mcp` executable exposes these tools:
- `parse_statements`
- `validate_statement_json`
- `inspect_parse_artifacts`

`parse_statements`
- accepts one or more local file paths
- writes normal per-statement debug artifacts
- writes a combined batch CSV under `<out>/batches/`

`validate_statement_json`
- validates an existing canonical JSON file

`inspect_parse_artifacts`
- reads an existing parse run directory
- returns key artifact paths and summary metadata

Transport behavior:
- the server accepts standard `Content-Length` framed stdio messages
- the server also accepts newline-delimited JSON framing used by LM Studio
- the server responds using the framing style detected from the client

## 4.5 Agent Contract

The `statement-parser-agent` executable is an orchestration layer, not a second parser.

Agent behavior:
- uses a chat-completions model host for conversation, tool selection, and summaries
- keeps parsing deterministic by routing parse work through MCP tools or shared Swift services
- defaults to privacy-aware summaries rather than quoting OCR text or transaction rows

Validated model-host path:
- LM Studio running a local OpenAI-compatible chat-completions endpoint

Compatibility note:
- other OpenAI-compatible chat-completions endpoints may work through `--lmstudio-base-url`
- those endpoints are not the primary documented contract

## 5. Pipeline Contract

### 5.1 Input Loading

Record the following in memory and in output metadata:
- absolute input path
- input filename
- input type
- file size when available to the caller

### 5.2 PDF Rendering

For PDF input:
- render every page to an image before OCR
- assign page numbers beginning at `1`
- write rendered page debug files as `rendered-pages/page-001.png`, `rendered-pages/page-002.png`, and so on

For image input:
- treat the single image as page `1`
- do not create synthetic extra pages

### 5.3 OCR

Use Apple Vision OCR on each page image.

Per-page OCR debug file naming:
- `ocr-pages/page-001.txt`
- `ocr-pages/page-002.txt`

OCR behavior:
- recognition level is `.accurate`
- language correction is disabled
- OCR languages are `en-US` and `en-CA`

OCR normalization rules:
- normalize line endings to `\n`
- trim leading and trailing whitespace on each line
- collapse repeated internal whitespace to a single space
- drop empty lines after normalization
- preserve line order
- preserve page order
- do not add punctuation
- do not infer missing characters

### 5.4 Normalized OCR Document

The combined OCR artifact is written as `normalized-ocr.txt`.

Document shape:
- each page begins with `--- PAGE <n> ---`
- page blocks are separated by blank lines

## 6. Transaction Section Detection

### 6.1 Start Rule

Locate the first page whose OCR text contains the exact substring:

```text
Transactions since your last statement
```

That page is the transaction start page.

Begin extraction at the first occurrence of that marker on that page.

### 6.2 Required Header Evidence

Within the start page, the parser must find token evidence for all of these headers:
- `TRANS DATE`
- `POSTING DATE`
- `DESCRIPTION`
- `AMOUNT ($)`

Implementation note:
- the current parser accepts OCR-split header tokens, so it checks token groups rather than requiring each full label on a single line

### 6.3 Continuation Rule

Continue scanning subsequent pages until the stop rule is matched. Do not assume the transaction section is limited to one page.

### 6.4 Stop Rule

Stop extraction at the first OCR line matching:

```text
Total for card number XXXX XXXX XXXX ####
```

Where:
- `X` is the literal masked digit marker
- `#` is a numeric digit from `0` to `9`

The parser must record:
- stop line text
- stop page
- final card suffix if present

Rows after this stop line must not be treated as transactions.

### 6.5 Missing Stop Marker

If the transaction section start marker is found but the stop marker is not found, fail the parse.

## 7. Statement Period and Year Resolution

### 7.1 Preferred Source

The parser first attempts to extract the statement period from page 1 OCR text using a line matching the form:

```text
Statement period Aug. 7, 2025 - Sep. 6, 2025
```

The parser extracts:
- `statement_period_start`
- `statement_period_end`

These values are normalized to `YYYY-MM-DD`.

### 7.2 Fallback Source

If page 1 OCR does not provide a parseable statement period, the parser falls back to a parseable date in the input filename.

Currently supported filename patterns:
- `MMMM d, yyyy`
- `MMM d, yyyy`
- `yyyy-MM-dd`
- `MM-dd-yyyy`
- `MM_dd_yyyy`
- a bare four-digit year such as `2025`

Fallback behavior:
- a full parsed filename date becomes a year-wide statement period from `YYYY-01-01` to `YYYY-12-31`
- a bare year also becomes `YYYY-01-01` to `YYYY-12-31`
- the parser records the filename evidence in `section-detection.json`
- output metadata records that filename fallback was used

### 7.3 Row Year Resolution

Transaction rows may omit the year in `TRANS DATE` and `POSTING DATE`.

When a row omits the year:
- resolve the year using the statement period
- accept an existing `YYYY-MM-DD` value unchanged
- accept month/day formats like `Aug 8`, `Aug. 8`, or `8/8`

Deterministic rule for year choice:
- if the statement period stays within one year, the month/day must fall inside that range
- if the statement period spans two years, assign the date to the year whose boundary range contains the month/day
- if no deterministic year fits, reject the row

## 8. Candidate Row Extraction Contract

Each extracted candidate row must represent one posted transaction from the statement table.

Expected source columns:
- `TRANS DATE`
- `POSTING DATE`
- `DESCRIPTION`
- `AMOUNT ($)`

### 8.1 Row Start Rules

The parser recognizes a row start when a line begins with:
- `Mon DD Mon DD`
- or a split form where the first line begins with `Mon DD` and the posting date appears on the next line

### 8.2 Continuation Rules

After row start, the parser may consume:
- description continuation lines
- standalone posting-date lines
- FX lines such as `USD 555.82@1.460400849`
- amount lines such as `811.72` or `12.34 CR`

The parser stops a row when it reaches:
- the next row start
- a page marker like `=== PAGE 4 ===`
- a subtotal line beginning with `Subtotal for `

### 8.3 Section Lines To Ignore

The parser ignores known table scaffolding such as:
- `Transactions since your last statement`
- `DATE`
- `TRANS POSTING`
- `DESCRIPTION`
- `AMOUNT ($)`
- OCR variant `AMOUNT (S)`
- `CARD NUMBER: ...`

## 9. Canonical Transaction Contract

Each validated transaction object must contain:
- `trans_date`
- `posting_date`
- `description`
- `amount`
- `debit_credit`
- `source_page`
- `evidence_text`

Optional fields:
- `currency`
- `card_suffix`

Rules:
- `description` preserves OCR wording with whitespace normalization only
- `amount` is normalized to plain decimal text with exactly two fraction digits
- trailing `CR` implies `debit_credit = "credit"`
- absence of trailing `CR` implies `debit_credit = "debit"`
- `currency` is currently inferred only when FX lines explicitly mention `USD`
- `card_suffix` is populated from the detected stop marker when available

## 10. Validation Rules

The validator must enforce:
- `trans_date` normalizes to `YYYY-MM-DD`
- `posting_date` normalizes to `YYYY-MM-DD`
- `description` is non-empty
- `amount` parses as a decimal and normalizes to two fractional digits
- `debit_credit` is exactly `debit` or `credit`
- `debit_credit` agrees with whether `evidence_text` contains a trailing `CR`
- `source_page` is positive
- `evidence_text` is non-empty
- placeholder value `unknown` is rejected in normalized text fields

Rejected rows are written to `rejections.json`.

## 11. Output Artifacts

For `parse`, the run directory contains:
- `manifest.json`
- `normalized-ocr.txt`
- `section-detection.json`
- `extracted-rows.json`
- `validated-output.json`
- `rejections.json`
- `transactions.csv`
- `ocr-pages/page-###.txt`
- `rendered-pages/page-###.png` for PDF inputs

`manifest.json` records:
- source path
- input filename
- timestamp
- page count
- model tag
- parser version
- whether filename fallback was used

`validated-output.json` contains:
- document metadata
- statement metadata
- validated transactions
- validation errors and warnings arrays

## 12. Out of Scope But Present in the Repo

The repository still contains an `Ollama.swift` client and `Modelfile`, but they are not part of the active parse pipeline described above. The current implementation contract is fully local and deterministic once OCR text is available.
