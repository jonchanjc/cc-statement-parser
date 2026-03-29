# Decision Record

## ADR-001: Use a Swift CLI as the Primary Runtime

### Context

The tool is local-only, macOS-specific, and needs direct access to Apple OCR and PDF frameworks. The working environment already includes Swift tooling.

### Decision

Build the parser as a Swift command-line tool using Swift Package Manager.

### Consequences

- Direct access to Vision, PDFKit, AppKit, and CoreGraphics
- Fewer cross-language boundaries in the OCR path
- Easy local distribution as a native executable
- macOS-only by design in v1

## ADR-002: Use Apple Vision as the Only OCR Backend in v1

### Context

The statements are local documents on macOS, and OCR quality plus deployment simplicity matter more than cross-platform portability.

### Decision

Use Apple Vision as the sole OCR backend in v1. Do not add Python OCR libraries or backend abstraction yet.

### Consequences

- Fewer dependencies and no extra OCR model downloads
- Strong native support for local PDF and image workflows
- No cross-platform OCR support in v1
- OCR normalization stays close to the native recognition output

## ADR-003: Parse Transactions Deterministically in Swift

### Context

The original design centered around sending bounded OCR text to Ollama for JSON extraction. The implemented parser now has enough statement-specific structure to extract rows directly from OCR text using deterministic rules. That removes a network dependency from the critical path and makes the run artifacts easier to reason about.

### Decision

Use deterministic Swift parsing as the active extraction path. Treat OCR text plus known table markers as the source of truth for row extraction.

### Consequences

- The parse command runs fully locally after OCR
- Extraction behavior is easier to test with unit tests and fixtures
- Fewer moving parts during normal execution
- The parser is narrower in scope and more tightly coupled to this statement family

## ADR-004: Keep Canonical JSON as Primary Output and Derive CSV

### Context

CSV alone cannot preserve validation metadata, rejection reasons, or provenance. The parser needs a structured source of truth before flat export.

### Decision

Use canonical validated JSON as the primary output. Generate transaction CSV from validated transactions only.

### Consequences

- Validation remains explicit and inspectable
- CSV stays simple and deterministic
- Downstream consumers can choose JSON or CSV depending on their needs

## ADR-005: Enforce a No-Guessing Policy

### Context

Bank statement parsing is sensitive to OCR noise. Filling gaps with plausible values would hide uncertainty and reduce trust.

### Decision

Do not infer missing facts unless the implementation has a deterministic rule for them. Use rejection instead of guessing.

### Consequences

- Output is more trustworthy
- Some rows may be rejected rather than partially completed
- Debug artifacts become important for understanding validation failures

## ADR-006: Write Full Debug Artifacts for Every Run

### Context

OCR and parsing pipelines can fail at multiple boundaries. Debugging is much faster when every stage leaves inspectable evidence.

### Decision

Write a debug bundle for every run, including OCR text, section-detection metadata, extracted candidate rows, validated output, and rejections.

### Consequences

- Easier troubleshooting and regression analysis
- Larger disk usage for outputs
- Better support for fixture creation and golden tests

## ADR-007: Detect Transactions by Known Statement Markers

### Context

These statements share a consistent format. Generic table heuristics would be less reliable than using stable textual markers already present in the document family.

### Decision

Detect the transaction section using:
- start marker: `Transactions since your last statement`
- expected headers by token evidence for `TRANS DATE`, `POSTING DATE`, `DESCRIPTION`, and `AMOUNT ($)`
- stop marker pattern: `Total for card number XXXX XXXX XXXX ####`

### Consequences

- More reliable extraction for this statement family
- Narrower scope and less generality across unrelated statement layouts
- Easier deterministic implementation

## ADR-008: Keep Ollama Code Out of the Active Parse Path

### Context

The repo still contains an Ollama client and a `Modelfile`. Those artifacts are useful as reference material and may support future experiments, but they do not match the active implementation.

### Decision

Do not make Ollama part of the current parse contract. Keep the parser documentation centered on the deterministic local path.

### Consequences

- Runtime expectations are simpler and more accurate
- Documentation aligns with the shipped behavior
- Reintroducing LLM extraction later would require a deliberate contract update

## ADR-009: Expose the Parser Through MCP Without Forking the Parser Logic

### Context

The standalone CLI is useful for direct local use, but external AI clients also need a tool-oriented interface. Duplicating the parser in a second runtime or language would increase drift risk and debugging cost.

### Decision

Expose parser capabilities through an MCP stdio server that calls the same Swift service layer as the CLI.

### Consequences

- External AI clients can invoke parser tools without a second parser implementation
- Batch parsing, artifact inspection, and JSON validation can be exposed as structured tools
- Parser fixes benefit the CLI and MCP surfaces together
- MCP transport behavior becomes part of the integration surface and must be tested carefully

## ADR-010: Keep the Agent Model Outside the Extraction Trust Boundary

### Context

The repo now includes `statement-parser-agent`, which improves local ergonomics for tool calling and summaries. However, statement extraction is sensitive and already has a deterministic Swift path.

### Decision

Use the model only for orchestration, tool selection, and summaries. Keep OCR interpretation, row extraction, normalization, and validation in deterministic Swift code.

### Consequences

- The parser remains locally testable and auditable
- Model quality affects usability, not extraction correctness
- The agent can use different compatible chat-completions backends without changing the parser contract
- Privacy posture stays simpler because high-value statement data need not be sent to a model for extraction

## ADR-011: Validate LM Studio as the Primary Agent Host While Tolerating Compatible Endpoints

### Context

The agent client talks to an OpenAI-compatible chat-completions endpoint. The actively tested local setup uses LM Studio, but the API shape may also allow other compatible local or remote endpoints.

### Decision

Document LM Studio as the validated model-host path for `statement-parser-agent`. Treat other OpenAI-compatible endpoints as possible but not primary contract targets.

### Consequences

- The repo has one clear documented setup for local agent usage
- Compatible endpoints may work without requiring a different agent design
- Docs stay precise about what has actually been validated
- Future backend expansion can be deliberate instead of implied

## ADR-012: Accept Multiple MCP Stdio Framing Styles for Client Compatibility

### Context

Terminal-driven MCP clients and LM Studio do not necessarily send the same stdio framing. The parser needs to interoperate with both without changing the underlying parser services.

### Decision

Accept both standard `Content-Length` framing and newline-delimited JSON framing in the MCP adapter, and reply using the framing style detected from the client.

### Consequences

- The MCP server works with a broader set of local clients
- Transport handling becomes slightly more complex
- The compatibility logic is isolated to the adapter layer rather than leaking into parser services
- Architecture docs can stay focused on system shape while protocol details live in the spec

## Rejected Alternatives

### Ollama as the Required Extraction Layer

Rejected for the active parser because deterministic extraction now covers the current statement format and removes a runtime dependency.

### Python OCR as Primary OCR Engine

Rejected because native Apple Vision is a better fit for local macOS OCR and avoids extra dependencies.

### Direct CSV-Only Output

Rejected because CSV cannot preserve validation state, rejection reasons, and provenance cleanly.

### GUI App First

Rejected because the CLI path is faster to implement, easier to test, and enough for local automation.

### Fuzzy Whole-Document Row Extraction

Rejected because extracting across the whole OCR corpus would be more ambiguous and less reliable than starting and stopping at known markers.
