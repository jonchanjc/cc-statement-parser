# AGENTS.md

## Project Snapshot

This repository is a local macOS Swift CLI for parsing a BMO credit card statement PDF or image into:
- canonical validated JSON
- CSV export
- full debug artifacts

As of March 22, 2026, the active implementation is deterministic and local-only after OCR. Do not assume Ollama is part of the current parse path.

The current parser logic and tests are specific to the BMO statement family in this repo. Do not describe it as a generic bank statement parser unless the code and tests are broadened intentionally.

## What Changed Recently

Recent documentation cleanup aligned the repo docs with the actual code:
- `docs/spec.md` now reflects the live deterministic parser
- `docs/architecture.md` now describes the Swift-only active pipeline
- `docs/decision.md` now records the shift away from Ollama in the active runtime
- `README.md` was rewritten into an actual usage guide

If a future chat starts cold, these docs are the first place to skim before touching code.

## Active Runtime

The live parse pipeline is:
1. Load one input file
2. Render PDF pages if needed
3. Run Apple Vision OCR
4. Detect statement period from page 1 OCR or filename fallback
5. Detect transaction section using known textual markers
6. Extract candidate rows deterministically in Swift
7. Build `TransactionRecord` values
8. Validate normalized output
9. Write JSON, CSV, and debug artifacts

## Important Truths

- The executable is `statement-parser`
- Build system is Swift Package Manager
- Minimum platform is macOS 13
- Supported inputs are `pdf`, `png`, `jpg`, `jpeg`, `tif`, `tiff`
- The tested statement family is BMO credit card statements
- The parse path is local and deterministic
- `Sources/StatementParserCLI/Ollama.swift` exists, but is not used by `parse`
- `Modelfile` exists in the repo, but is not part of the active parser contract

## CLI Contract

Current commands:

```text
statement-parser parse <input-path> --out <dir>
statement-parser ocr <input-path> --out <dir>
statement-parser validate <json-path>
```

Notes:
- `parse` currently accepts `--model` and `--ollama-host` in argument parsing, but they are ignored and the model tag is hardcoded to `deterministic-parser`
- `ocr` disables those network-related flags

## Key Files

- `README.md`: user-facing usage guide
- `docs/spec.md`: implementation contract
- `docs/architecture.md`: system shape and data flow
- `docs/decision.md`: architecture decisions and rejected alternatives
- `Sources/StatementParserCLI/main.swift`: CLI entrypoint and command wiring
- `Sources/StatementParserCLI/OCR.swift`: PDF rendering and Apple Vision OCR
- `Sources/StatementParserCLI/Parsing.swift`: section detection, statement period parsing, row extraction
- `Sources/StatementParserCLI/Validation.swift`: normalization, validation, CSV export
- `Sources/StatementParserCLI/Models.swift`: shared data models
- `Sources/StatementParserCLI/IO.swift`: file and output helpers
- `Tests/StatementParserCLITests/StatementParserCLITests.swift`: main regression tests

## Parsing Rules To Remember

- Transaction section starts at `Transactions since your last statement`
- Required header evidence is based on token presence, not necessarily whole-line OCR matches
- Transaction section stops at `Total for card number XXXX XXXX XXXX ####`
- Card suffix comes from that stop marker
- Statement period is preferred from page 1 OCR
- If OCR statement period is missing, filename fallback is allowed
- Rows may be split across multiple OCR lines
- Trailing `CR` means `credit`; absence of trailing `CR` means `debit`
- `USD` currency is inferred only when explicit FX evidence exists
- The parser rejects ambiguous or incomplete rows instead of guessing

## Output Layout

Given `--out output`, parse writes:

```text
output/
  csv/
    <timestamp>-<input-slug>.csv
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

## Known Environment Issues

When we last worked on this repo:
- `swift test` did not complete in the Codex sandbox
- one failure was sandbox-related module cache permissions
- another failure was a local Swift toolchain / SDK mismatch

So if tests fail again, do not immediately assume the code is broken. Check whether the failure is environmental before changing source.

## Working Norms For Future Chats

- Read `README.md` and the docs first before re-deriving architecture from source
- Avoid describing the app as “Ollama-based” unless the code is changed back to use it
- When updating docs, keep them aligned to the current implementation, not the historical plan
- Do not revert untracked local files like `.DS_Store` or `Modelfile` unless explicitly asked
- If committing, scope the commit to the files actually changed

## Default Privacy Posture

- Treat statement PDFs, OCR text, validated JSON, CSV rows, and debug artifacts as local-first sensitive data
- Prefer running the parser, validator, and batch-combine flow locally without surfacing statement contents into chat context
- By default, report only high-level status such as success/failure, counts, and output paths
- Do not open or quote transaction rows, OCR text, or debug artifacts unless needed to complete the task or explicitly requested by the user
- If inspection is necessary to debug a failure, minimize exposure: read the smallest relevant slice and summarize the issue without reproducing more statement content than needed
- When a local-only path is available, prefer it over any workflow that would require sending statement content to a remote service

## Good First Checks After Time Away

If the user returns after a long gap, quickly inspect:
- `git status --short`
- `README.md`
- `docs/spec.md`
- `Sources/StatementParserCLI/main.swift`
- `Tests/StatementParserCLITests/StatementParserCLITests.swift`

That is usually enough to reconstruct the current state without rereading the whole repo.
