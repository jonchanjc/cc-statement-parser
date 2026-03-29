import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct ParseArtifacts: Codable {
    let runDirectory: String
    let validatedJSONPath: String
    let rejectionsPath: String
    let transactionsCSVPath: String
    let normalizedOCRPath: String
    let sectionDetectionPath: String
    let extractedRowsPath: String
    let manifestPath: String
}

struct OCRArtifacts: Codable {
    let runDirectory: String
    let normalizedOCRPath: String
    let ocrPagesDirectory: String
    let renderedPagesDirectory: String
}

struct ParseRunResult {
    let output: StatementOutput
    let rejections: [RejectedTransaction]
    let artifacts: ParseArtifacts
}

struct OCRRunResult {
    let artifacts: OCRArtifacts
}

struct BatchParseOptions {
    let paths: [String]
    let outDir: String
    let combinedCSVName: String?
    let strictMode: Bool
}

struct BatchParseSummary: Codable {
    let requestedCount: Int
    let succeededCount: Int
    let failedCount: Int
    let totalTransactions: Int
}

struct BatchParseSuccess: Codable {
    let inputPath: String
    let statementPeriodStart: String
    let statementPeriodEnd: String
    let cardSuffix: String?
    let transactionCount: Int
    let runDirectory: String
    let validatedJSONPath: String
    let statementCSVPath: String
}

struct BatchParseFailure: Codable {
    let inputPath: String
    let stage: String
    let error: String
}

struct BatchArtifacts: Codable {
    let batchDirectory: String
    let combinedCSVPath: String?
    let manifestPath: String
    let summaryJSONPath: String
}

struct BatchParseResult: Codable {
    let summary: BatchParseSummary
    let successes: [BatchParseSuccess]
    let failures: [BatchParseFailure]
    let artifacts: BatchArtifacts
}

struct BatchManifest: Codable {
    let requestedPaths: [String]
    let strictMode: Bool
    let summary: BatchParseSummary
    let successes: [BatchParseSuccess]
    let failures: [BatchParseFailure]
    let generatedAt: String
}

struct ValidationCheckResult: Codable {
    let ok: Bool
    let errorCount: Int
    let message: String
}

struct ArtifactInspectionResult: Codable {
    let runDirectory: String
    let manifestPath: String
    let validatedJSONPath: String
    let csvPath: String
    let rejectionsPath: String
    let sectionDetectionPath: String
    let normalizedOCRPath: String
    let extractedRowsPath: String
    let transactionCount: Int?
    let statementPeriodStart: String?
    let statementPeriodEnd: String?
    let cardSuffix: String?
}

struct StrictBatchParseError: Error {
    let result: BatchParseResult
}

enum StatementParserService {
    static func parse(inputPath: String, outDir: String, model: String = "deterministic-parser") throws -> ParseRunResult {
        let inputType = try FileIO.inputType(for: inputPath)
        let roots = try FileIO.rootOutputDirectories(for: outDir)
        let timestamp = FileIO.timestampString()
        let runDirectory = roots.debug.appendingPathComponent("\(timestamp)-\(FileIO.slug(for: inputPath))", isDirectory: true)
        let runCSVURL = runDirectory.appendingPathComponent("transactions.csv")
        let rootCSVURL = roots.csv.appendingPathComponent("\(timestamp)-\(FileIO.slug(for: inputPath)).csv")

        try FileIO.ensureDirectory(runDirectory)
        try FileIO.ensureDirectory(runDirectory.appendingPathComponent("ocr-pages", isDirectory: true))
        try FileIO.ensureDirectory(runDirectory.appendingPathComponent("rendered-pages", isDirectory: true))

        let pages = try OCRProcessor.extractPages(from: inputPath)
        guard !pages.isEmpty else {
            throw CLIError(message: "No OCR pages were produced")
        }

        try writeOCRArtifacts(pages: pages, inputPath: inputPath, runDirectory: runDirectory, inputType: inputType)

        let normalizedOCRURL = runDirectory.appendingPathComponent("normalized-ocr.txt")
        let normalizedOCR = StatementParser.normalizedOCRDocument(from: pages)
        try FileIO.writeText(normalizedOCR, to: normalizedOCRURL)

        let statementPeriodResult = try StatementParser.detectStatementPeriod(pages: pages, inputPath: inputPath)
        let sectionResult = try StatementParser.detectSection(
            pages: pages,
            statementPeriod: statementPeriodResult.0,
            filenameFallbackEvidence: statementPeriodResult.filenameFallbackEvidence
        )
        let sectionDetectionURL = runDirectory.appendingPathComponent("section-detection.json")
        try FileIO.writeJSON(sectionResult.section, to: sectionDetectionURL)

        let rows = try StatementParser.extractCandidateRows(from: sectionResult.boundedText)
        let extractedRowsURL = runDirectory.appendingPathComponent("extracted-rows.json")
        try FileIO.writeJSON(rows, to: extractedRowsURL)
        let records = StatementParser.buildTransactionRecords(
            from: rows,
            cardSuffix: sectionResult.section.cardSuffix
        )

        let validation = Validator.buildOutput(
            records: records,
            sourcePath: inputPath,
            pageCount: pages.count,
            model: model,
            ollamaHost: "",
            inputType: inputType,
            statementPeriod: statementPeriodResult.0,
            cardSuffix: sectionResult.section.cardSuffix
        )

        let output = validation.0
        let rejections = validation.1
        if output.transactions.isEmpty {
            throw CLIError(message: "No valid transactions were produced")
        }

        let manifest = RunManifest(
            sourcePath: inputPath,
            inputFilename: URL(fileURLWithPath: inputPath).lastPathComponent,
            timestamp: timestamp,
            pageCount: pages.count,
            modelTag: model,
            ollamaHost: "",
            parserVersion: FileIO.parserVersion,
            filenameFallbackUsed: statementPeriodResult.0.source == "filename"
        )
        let manifestURL = runDirectory.appendingPathComponent("manifest.json")
        let validatedOutputURL = runDirectory.appendingPathComponent("validated-output.json")
        let rejectionsURL = runDirectory.appendingPathComponent("rejections.json")
        try FileIO.writeJSON(manifest, to: manifestURL)
        try FileIO.writeJSON(output, to: validatedOutputURL)
        try FileIO.writeJSON(rejections, to: rejectionsURL)
        try CSVWriter.write(transactions: output.transactions, to: runCSVURL)
        try CSVWriter.write(transactions: output.transactions, to: rootCSVURL)

        return ParseRunResult(
            output: output,
            rejections: rejections,
            artifacts: ParseArtifacts(
                runDirectory: runDirectory.path,
                validatedJSONPath: validatedOutputURL.path,
                rejectionsPath: rejectionsURL.path,
                transactionsCSVPath: runCSVURL.path,
                normalizedOCRPath: normalizedOCRURL.path,
                sectionDetectionPath: sectionDetectionURL.path,
                extractedRowsPath: extractedRowsURL.path,
                manifestPath: manifestURL.path
            )
        )
    }

    static func ocr(inputPath: String, outDir: String) throws -> OCRRunResult {
        let inputType = try FileIO.inputType(for: inputPath)
        let roots = try FileIO.rootOutputDirectories(for: outDir)
        let timestamp = FileIO.timestampString()
        let runDirectory = roots.debug.appendingPathComponent("\(timestamp)-\(FileIO.slug(for: inputPath))", isDirectory: true)
        try FileIO.ensureDirectory(runDirectory)
        let ocrPagesDirectory = runDirectory.appendingPathComponent("ocr-pages", isDirectory: true)
        let renderedPagesDirectory = runDirectory.appendingPathComponent("rendered-pages", isDirectory: true)
        try FileIO.ensureDirectory(ocrPagesDirectory)
        try FileIO.ensureDirectory(renderedPagesDirectory)

        let pages = try OCRProcessor.extractPages(from: inputPath)
        try writeOCRArtifacts(pages: pages, inputPath: inputPath, runDirectory: runDirectory, inputType: inputType)
        let normalizedOCRURL = runDirectory.appendingPathComponent("normalized-ocr.txt")
        let normalizedOCR = StatementParser.normalizedOCRDocument(from: pages)
        try FileIO.writeText(normalizedOCR, to: normalizedOCRURL)

        return OCRRunResult(
            artifacts: OCRArtifacts(
                runDirectory: runDirectory.path,
                normalizedOCRPath: normalizedOCRURL.path,
                ocrPagesDirectory: ocrPagesDirectory.path,
                renderedPagesDirectory: renderedPagesDirectory.path
            )
        )
    }

    static func validate(jsonPath: String) throws -> ValidationCheckResult {
        let data = try Data(contentsOf: URL(fileURLWithPath: jsonPath))
        let output = try Validator.validateCanonicalJSON(data: data)
        return ValidationCheckResult(
            ok: true,
            errorCount: output.validation.errors.count,
            message: "Validation OK: \(URL(fileURLWithPath: jsonPath).path)"
        )
    }

    static func inspectArtifacts(runDirectory: String) throws -> ArtifactInspectionResult {
        let base = URL(fileURLWithPath: runDirectory, isDirectory: true)
        let manifestPath = base.appendingPathComponent("manifest.json").path
        let validatedJSONPath = base.appendingPathComponent("validated-output.json").path
        let csvPath = base.appendingPathComponent("transactions.csv").path
        let rejectionsPath = base.appendingPathComponent("rejections.json").path
        let sectionDetectionPath = base.appendingPathComponent("section-detection.json").path
        let normalizedOCRPath = base.appendingPathComponent("normalized-ocr.txt").path
        let extractedRowsPath = base.appendingPathComponent("extracted-rows.json").path

        let fm = FileManager.default
        let required = [
            manifestPath,
            validatedJSONPath,
            csvPath,
            rejectionsPath,
            sectionDetectionPath,
            normalizedOCRPath,
            extractedRowsPath,
        ]
        for path in required where !fm.fileExists(atPath: path) {
            throw CLIError(message: "Missing artifact: \(path)")
        }

        let data = try Data(contentsOf: URL(fileURLWithPath: validatedJSONPath))
        let output = try JSONDecoder.statementParserDecoder().decode(StatementOutput.self, from: data)

        return ArtifactInspectionResult(
            runDirectory: base.path,
            manifestPath: manifestPath,
            validatedJSONPath: validatedJSONPath,
            csvPath: csvPath,
            rejectionsPath: rejectionsPath,
            sectionDetectionPath: sectionDetectionPath,
            normalizedOCRPath: normalizedOCRPath,
            extractedRowsPath: extractedRowsPath,
            transactionCount: output.transactions.count,
            statementPeriodStart: output.statement.statementPeriodStart,
            statementPeriodEnd: output.statement.statementPeriodEnd,
            cardSuffix: output.statement.cardSuffix
        )
    }

    static func parseBatch(options: BatchParseOptions) throws -> BatchParseResult {
        try BatchParseCoordinator().run(options: options)
    }

    private static func writeOCRArtifacts(pages: [OCRPage], inputPath: String, runDirectory: URL, inputType: String) throws {
        if inputType == "pdf" {
            let images = try OCRProcessor.renderPDFPages(from: inputPath)
            for (index, image) in images.enumerated() {
                let destination = runDirectory
                    .appendingPathComponent("rendered-pages", isDirectory: true)
                    .appendingPathComponent(String(format: "page-%03d.png", index + 1))
                try writePNG(image: image, to: destination)
            }
        }

        for page in pages {
            let destination = runDirectory
                .appendingPathComponent("ocr-pages", isDirectory: true)
                .appendingPathComponent(String(format: "page-%03d.txt", page.pageNumber))
            try FileIO.writeText(page.text + "\n", to: destination)
        }
    }

    private static func writePNG(image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CLIError(message: "Failed to create PNG destination")
        }
        CGImageDestinationAddImage(destination, image, nil)
        if !CGImageDestinationFinalize(destination) {
            throw CLIError(message: "Failed to write rendered page image")
        }
    }
}

struct BatchParseCoordinator {
    let parseSingle: (String, String) throws -> ParseRunResult

    init(parseSingle: @escaping (String, String) throws -> ParseRunResult = { try StatementParserService.parse(inputPath: $0, outDir: $1) }) {
        self.parseSingle = parseSingle
    }

    func run(options: BatchParseOptions) throws -> BatchParseResult {
        guard !options.paths.isEmpty else {
            throw CLIError(message: "parse_statements requires at least one path")
        }

        let resolvedOutDir = URL(fileURLWithPath: options.outDir, isDirectory: true).path
        let batchDirectory = try makeBatchDirectory(outDir: resolvedOutDir)

        var successes = [BatchParseSuccess]()
        var failures = [BatchParseFailure]()
        var combinedTransactions = [TransactionRecord]()

        for originalPath in options.paths {
            let inputPath = URL(fileURLWithPath: originalPath).path
            do {
                guard FileManager.default.fileExists(atPath: inputPath) else {
                    throw CLIError(message: "Input file does not exist: \(inputPath)")
                }
                _ = try FileIO.inputType(for: inputPath)
            } catch {
                failures.append(BatchParseFailure(inputPath: inputPath, stage: "input_validation", error: error.localizedDescription))
                continue
            }

            do {
                let parseResult = try parseSingle(inputPath, resolvedOutDir)
                combinedTransactions.append(contentsOf: parseResult.output.transactions)
                successes.append(
                    BatchParseSuccess(
                        inputPath: inputPath,
                        statementPeriodStart: parseResult.output.statement.statementPeriodStart,
                        statementPeriodEnd: parseResult.output.statement.statementPeriodEnd,
                        cardSuffix: parseResult.output.statement.cardSuffix,
                        transactionCount: parseResult.output.transactions.count,
                        runDirectory: parseResult.artifacts.runDirectory,
                        validatedJSONPath: parseResult.artifacts.validatedJSONPath,
                        statementCSVPath: parseResult.artifacts.transactionsCSVPath
                    )
                )
            } catch {
                failures.append(BatchParseFailure(inputPath: inputPath, stage: "parse", error: error.localizedDescription))
            }
        }

        let summary = BatchParseSummary(
            requestedCount: options.paths.count,
            succeededCount: successes.count,
            failedCount: failures.count,
            totalTransactions: combinedTransactions.count
        )

        let combinedCSVPath = try writeCombinedCSV(
            transactions: combinedTransactions,
            batchDirectory: batchDirectory,
            preferredName: options.combinedCSVName
        )
        let summaryJSONPath = batchDirectory.appendingPathComponent("summary.json").path
        let manifestPath = batchDirectory.appendingPathComponent("manifest.json").path
        let result = BatchParseResult(
            summary: summary,
            successes: successes,
            failures: failures,
            artifacts: BatchArtifacts(
                batchDirectory: batchDirectory.path,
                combinedCSVPath: combinedCSVPath,
                manifestPath: manifestPath,
                summaryJSONPath: summaryJSONPath
            )
        )

        let manifest = BatchManifest(
            requestedPaths: options.paths.map { URL(fileURLWithPath: $0).path },
            strictMode: options.strictMode,
            summary: summary,
            successes: successes,
            failures: failures,
            generatedAt: FileIO.timestampString()
        )
        try FileIO.writeJSON(result, to: URL(fileURLWithPath: summaryJSONPath))
        try FileIO.writeJSON(manifest, to: URL(fileURLWithPath: manifestPath))

        if options.strictMode, !failures.isEmpty {
            throw StrictBatchParseError(result: result)
        }

        if successes.isEmpty {
            throw StrictBatchParseError(result: result)
        }

        return result
    }

    private func makeBatchDirectory(outDir: String) throws -> URL {
        let root = URL(fileURLWithPath: outDir, isDirectory: true)
            .appendingPathComponent("batches", isDirectory: true)
        try FileIO.ensureDirectory(root)
        let directory = root.appendingPathComponent("\(FileIO.timestampString())-batch", isDirectory: true)
        try FileIO.ensureDirectory(directory)
        return directory
    }

    private func writeCombinedCSV(transactions: [TransactionRecord], batchDirectory: URL, preferredName: String?) throws -> String? {
        guard !transactions.isEmpty else {
            return nil
        }

        let filename = sanitizedCombinedCSVName(preferredName)
        let batchCSVURL = batchDirectory.appendingPathComponent(filename)
        try CSVWriter.write(transactions: transactions, to: batchCSVURL)
        return batchCSVURL.path
    }

    private func sanitizedCombinedCSVName(_ preferredName: String?) -> String {
        guard let preferredName,
              !preferredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "combined-transactions.csv"
        }

        let trimmed = preferredName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasSuffix(".csv") {
            return trimmed
        }
        return "\(trimmed).csv"
    }
}
