import Foundation
import XCTest
@testable import StatementParserCLI

final class MCPAndServiceTests: XCTestCase {
    func testCLIParseCommandReturnsExpectedOutputLines() throws {
        let output = try StatementParserCLIExecutor(
            parseAction: { options in
                XCTAssertEqual(options.inputPath, "/tmp/input.pdf")
                XCTAssertEqual(options.outDir, "/tmp/out")
                return ParseRunResult(
                    output: Self.sampleStatementOutput(),
                    rejections: [],
                    artifacts: ParseArtifacts(
                        runDirectory: "/tmp/out/debug/run-1",
                        validatedJSONPath: "/tmp/out/debug/run-1/validated-output.json",
                        rejectionsPath: "/tmp/out/debug/run-1/rejections.json",
                        transactionsCSVPath: "/tmp/out/debug/run-1/transactions.csv",
                        normalizedOCRPath: "/tmp/out/debug/run-1/normalized-ocr.txt",
                        sectionDetectionPath: "/tmp/out/debug/run-1/section-detection.json",
                        extractedRowsPath: "/tmp/out/debug/run-1/extracted-rows.json",
                        manifestPath: "/tmp/out/debug/run-1/manifest.json"
                    )
                )
            }
        ).run(arguments: ["parse", "/tmp/input.pdf", "--out", "/tmp/out"])

        XCTAssertEqual(output, [
            "Validated JSON: /tmp/out/debug/run-1/validated-output.json",
            "CSV: /tmp/out/debug/run-1/transactions.csv",
            "Debug: /tmp/out/debug/run-1",
        ])
    }

    func testCLIValidateCommandReturnsExpectedOutputLine() throws {
        let output = try StatementParserCLIExecutor(
            validateAction: { path in
                XCTAssertEqual(path, "/tmp/output.json")
                return ValidationCheckResult(ok: true, errorCount: 0, message: "Validation OK: /tmp/output.json")
            }
        ).run(arguments: ["validate", "/tmp/output.json"])

        XCTAssertEqual(output, ["Validation OK: /tmp/output.json"])
    }

    func testBatchParseCoordinatorCombinesSuccessfulStatementsAndWritesArtifacts() throws {
        let tempDir = try makeTempDirectory()
        let inputOne = tempDir.appendingPathComponent("one.pdf")
        let inputTwo = tempDir.appendingPathComponent("two.png")
        FileManager.default.createFile(atPath: inputOne.path, contents: Data())
        FileManager.default.createFile(atPath: inputTwo.path, contents: Data())

        let outputRoot = tempDir.appendingPathComponent("output", isDirectory: true)
        let runOne = try makeFakeParseRun(baseDir: tempDir, runName: "run-one", transaction: Self.sampleTransaction(description: "Coffee"))
        let runTwo = try makeFakeParseRun(baseDir: tempDir, runName: "run-two", transaction: Self.sampleTransaction(description: "Books"))

        var queue = [runOne, runTwo]
        let coordinator = BatchParseCoordinator(parseSingle: { _, _ in
            queue.removeFirst()
        })

        let result = try coordinator.run(
            options: BatchParseOptions(
                paths: [inputOne.path, inputTwo.path],
                outDir: outputRoot.path,
                combinedCSVName: nil,
                strictMode: false
            )
        )

        XCTAssertEqual(result.summary.requestedCount, 2)
        XCTAssertEqual(result.summary.succeededCount, 2)
        XCTAssertEqual(result.summary.failedCount, 0)
        XCTAssertEqual(result.summary.totalTransactions, 2)
        XCTAssertEqual(result.successes.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.artifacts.manifestPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.artifacts.summaryJSONPath))
        XCTAssertNotNil(result.artifacts.combinedCSVPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.artifacts.combinedCSVPath!))

        let csv = try String(contentsOfFile: result.artifacts.combinedCSVPath!, encoding: .utf8)
        XCTAssertTrue(csv.contains("Coffee"))
        XCTAssertTrue(csv.contains("Books"))
    }

    func testBatchParseCoordinatorReturnsPartialSuccessWhenOnePathIsMissing() throws {
        let tempDir = try makeTempDirectory()
        let goodInput = tempDir.appendingPathComponent("good.pdf")
        FileManager.default.createFile(atPath: goodInput.path, contents: Data())
        let missingInput = tempDir.appendingPathComponent("missing.pdf")

        let outputRoot = tempDir.appendingPathComponent("output", isDirectory: true)
        let successRun = try makeFakeParseRun(baseDir: tempDir, runName: "run-success", transaction: Self.sampleTransaction(description: "Only one"))
        let coordinator = BatchParseCoordinator(parseSingle: { _, _ in successRun })

        let result = try coordinator.run(
            options: BatchParseOptions(
                paths: [goodInput.path, missingInput.path],
                outDir: outputRoot.path,
                combinedCSVName: "merged",
                strictMode: false
            )
        )

        XCTAssertEqual(result.summary.succeededCount, 1)
        XCTAssertEqual(result.summary.failedCount, 1)
        XCTAssertEqual(result.failures.first?.stage, "input_validation")
        XCTAssertEqual(URL(fileURLWithPath: result.artifacts.combinedCSVPath!).lastPathComponent, "merged.csv")
    }

    func testBatchParseCoordinatorThrowsStrictErrorWhenStrictModeEnabled() throws {
        let tempDir = try makeTempDirectory()
        let goodInput = tempDir.appendingPathComponent("good.pdf")
        let badInput = tempDir.appendingPathComponent("bad.pdf")
        FileManager.default.createFile(atPath: goodInput.path, contents: Data())
        FileManager.default.createFile(atPath: badInput.path, contents: Data())

        let outputRoot = tempDir.appendingPathComponent("output", isDirectory: true)
        let successRun = try makeFakeParseRun(baseDir: tempDir, runName: "strict-success", transaction: Self.sampleTransaction(description: "Strict"))
        var calls = 0
        let coordinator = BatchParseCoordinator(parseSingle: { path, _ in
            defer { calls += 1 }
            if path == badInput.path {
                throw CLIError(message: "boom")
            }
            return successRun
        })

        do {
            _ = try coordinator.run(
                options: BatchParseOptions(
                    paths: [goodInput.path, badInput.path],
                    outDir: outputRoot.path,
                    combinedCSVName: nil,
                    strictMode: true
                )
            )
            XCTFail("Expected strict mode to throw")
        } catch let error as StrictBatchParseError {
            XCTAssertEqual(error.result.summary.succeededCount, 1)
            XCTAssertEqual(error.result.summary.failedCount, 1)
            XCTAssertEqual(calls, 2)
            XCTAssertTrue(FileManager.default.fileExists(atPath: error.result.artifacts.manifestPath))
        }
    }

    func testBatchParseCoordinatorThrowsWhenNothingSucceeds() throws {
        let tempDir = try makeTempDirectory()
        let missingInput = tempDir.appendingPathComponent("missing.pdf")
        let outputRoot = tempDir.appendingPathComponent("output", isDirectory: true)
        let coordinator = BatchParseCoordinator(parseSingle: { _, _ in
            XCTFail("parseSingle should not be called for missing input")
            throw CLIError(message: "unexpected")
        })

        do {
            _ = try coordinator.run(
                options: BatchParseOptions(
                    paths: [missingInput.path],
                    outDir: outputRoot.path,
                    combinedCSVName: nil,
                    strictMode: false
                )
            )
            XCTFail("Expected no-success batch to throw")
        } catch let error as StrictBatchParseError {
            XCTAssertEqual(error.result.summary.succeededCount, 0)
            XCTAssertEqual(error.result.summary.failedCount, 1)
            XCTAssertNil(error.result.artifacts.combinedCSVPath)
            XCTAssertTrue(FileManager.default.fileExists(atPath: error.result.artifacts.manifestPath))
        }
    }

    func testValidateStatementJSONAcceptsValidOutputAndRejectsInvalidOutput() throws {
        let tempDir = try makeTempDirectory()
        let validPath = tempDir.appendingPathComponent("valid.json")
        let invalidPath = tempDir.appendingPathComponent("invalid.json")

        try FileIO.writeJSON(Self.sampleStatementOutput(), to: validPath)
        var invalidTransaction = Self.sampleTransaction()
        invalidTransaction.amount = "not-a-decimal"
        let invalid = Self.sampleStatementOutput(transactions: [invalidTransaction])
        try FileIO.writeJSON(invalid, to: invalidPath)

        let validResult = try StatementParserService.validate(jsonPath: validPath.path)
        XCTAssertTrue(validResult.ok)
        XCTAssertEqual(validResult.message, "Validation OK: \(validPath.path)")

        XCTAssertThrowsError(try StatementParserService.validate(jsonPath: invalidPath.path))
    }

    func testInspectParseArtifactsReturnsExpectedMetadata() throws {
        let tempDir = try makeTempDirectory()
        let runDir = tempDir.appendingPathComponent("run", isDirectory: true)
        try FileIO.ensureDirectory(runDir)
        try FileIO.writeJSON(
            RunManifest(
                sourcePath: "/tmp/input.pdf",
                inputFilename: "input.pdf",
                timestamp: "2026-03-28T12-00-00Z",
                pageCount: 1,
                modelTag: "deterministic-parser",
                ollamaHost: "",
                parserVersion: FileIO.parserVersion,
                filenameFallbackUsed: false
            ),
            to: runDir.appendingPathComponent("manifest.json")
        )
        try FileIO.writeJSON(Self.sampleStatementOutput(), to: runDir.appendingPathComponent("validated-output.json"))
        try FileIO.writeJSON([RejectedTransaction](), to: runDir.appendingPathComponent("rejections.json"))
        try FileIO.writeJSON(
            SectionDetection(
                startPage: 1,
                startMarkerText: "Transactions since your last statement",
                headerLabelsFound: ["TRANS DATE", "POSTING DATE", "DESCRIPTION", "AMOUNT ($)"],
                stopLineText: "Total for card number XXXX XXXX XXXX 1111",
                stopPage: 1,
                statementPeriodEvidence: "Statement period Aug. 7, 2025 - Sep. 6, 2025",
                yearSource: "statement_period",
                filenameFallbackEvidence: nil,
                cardSuffix: "1111"
            ),
            to: runDir.appendingPathComponent("section-detection.json")
        )
        try FileIO.writeJSON([CandidateTransactionRow](), to: runDir.appendingPathComponent("extracted-rows.json"))
        try FileIO.writeText("--- PAGE 1 ---\ntext\n", to: runDir.appendingPathComponent("normalized-ocr.txt"))
        try FileIO.writeText(CSVWriter.header + "\n", to: runDir.appendingPathComponent("transactions.csv"))

        let result = try StatementParserService.inspectArtifacts(runDirectory: runDir.path)
        XCTAssertEqual(result.transactionCount, 1)
        XCTAssertEqual(result.statementPeriodStart, "2025-08-07")
        XCTAssertEqual(result.cardSuffix, "1111")
        XCTAssertEqual(result.runDirectory, runDir.path)
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileIO.ensureDirectory(directory)
        return directory
    }

    private func makeFakeParseRun(baseDir: URL, runName: String, transaction: TransactionRecord) throws -> ParseRunResult {
        let runDir = baseDir.appendingPathComponent(runName, isDirectory: true)
        try FileIO.ensureDirectory(runDir)
        let output = Self.sampleStatementOutput(transactions: [transaction])
        let validatedJSONPath = runDir.appendingPathComponent("validated-output.json")
        let rejectionsPath = runDir.appendingPathComponent("rejections.json")
        let csvPath = runDir.appendingPathComponent("transactions.csv")
        let normalizedOCRPath = runDir.appendingPathComponent("normalized-ocr.txt")
        let sectionDetectionPath = runDir.appendingPathComponent("section-detection.json")
        let extractedRowsPath = runDir.appendingPathComponent("extracted-rows.json")
        let manifestPath = runDir.appendingPathComponent("manifest.json")

        try FileIO.writeJSON(output, to: validatedJSONPath)
        try FileIO.writeJSON([RejectedTransaction](), to: rejectionsPath)
        try CSVWriter.write(transactions: output.transactions, to: csvPath)
        try FileIO.writeText("--- PAGE 1 ---\ntext\n", to: normalizedOCRPath)
        try FileIO.writeJSON([String: String](), to: sectionDetectionPath)
        try FileIO.writeJSON([String](), to: extractedRowsPath)
        try FileIO.writeJSON(["name": runName], to: manifestPath)

        return ParseRunResult(
            output: output,
            rejections: [],
            artifacts: ParseArtifacts(
                runDirectory: runDir.path,
                validatedJSONPath: validatedJSONPath.path,
                rejectionsPath: rejectionsPath.path,
                transactionsCSVPath: csvPath.path,
                normalizedOCRPath: normalizedOCRPath.path,
                sectionDetectionPath: sectionDetectionPath.path,
                extractedRowsPath: extractedRowsPath.path,
                manifestPath: manifestPath.path
            )
        )
    }

    private static func sampleStatementOutput(transactions: [TransactionRecord] = [sampleTransaction()]) -> StatementOutput {
        StatementOutput(
            document: DocumentMetadata(
                sourcePath: "/tmp/input.pdf",
                pageCount: 1,
                model: "deterministic-parser",
                parserVersion: FileIO.parserVersion,
                ollamaHost: "",
                inputType: "pdf",
                filenameFallbackUsed: false
            ),
            statement: StatementMetadata(
                statementPeriodStart: "2025-08-07",
                statementPeriodEnd: "2025-09-06",
                cardSuffix: "1111"
            ),
            transactions: transactions,
            validation: ValidationContainer(errors: [], warnings: [])
        )
    }

    private static func sampleTransaction(description: String = "Sample Cafe") -> TransactionRecord {
        TransactionRecord(
            transDate: "2025-08-08",
            postingDate: "2025-08-09",
            description: description,
            amount: "12.34",
            debitCredit: "debit",
            currency: nil,
            cardSuffix: "1111",
            sourcePage: 1,
            evidenceText: "Aug 8 Aug 9 \(description) 12.34"
        )
    }
}
