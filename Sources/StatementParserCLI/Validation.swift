import Foundation

enum Validator {
    static func buildOutput(
        records: [TransactionRecord],
        sourcePath: String,
        pageCount: Int,
        model: String,
        ollamaHost: String,
        inputType: String,
        statementPeriod: StatementPeriod,
        cardSuffix: String?
    ) -> (StatementOutput, [RejectedTransaction]) {
        var valid = [TransactionRecord]()
        var rejections = [RejectedTransaction]()

        for (index, var record) in records.enumerated() {
            let messages = validate(record: &record, statementPeriod: statementPeriod, defaultCardSuffix: cardSuffix)
            if messages.isEmpty {
                valid.append(record)
            } else {
                rejections.append(RejectedTransaction(index: index, original: record, reasons: messages))
            }
        }

        let errors = rejections.flatMap(\.reasons)
        let output = StatementOutput(
            document: DocumentMetadata(
                sourcePath: URL(fileURLWithPath: sourcePath).path,
                pageCount: pageCount,
                model: model,
                parserVersion: FileIO.parserVersion,
                ollamaHost: ollamaHost,
                inputType: inputType,
                filenameFallbackUsed: statementPeriod.source == "filename"
            ),
            statement: StatementMetadata(
                statementPeriodStart: statementPeriod.start,
                statementPeriodEnd: statementPeriod.end,
                cardSuffix: cardSuffix
            ),
            transactions: valid,
            validation: ValidationContainer(errors: errors, warnings: [])
        )
        return (output, rejections)
    }

    static func validateCanonicalJSON(data: Data) throws -> StatementOutput {
        let decoded = try JSONDecoder.statementParserDecoder().decode(StatementOutput.self, from: data)
        var errors = [ValidationMessage]()

        for (index, transaction) in decoded.transactions.enumerated() {
            var record = transaction
            let period = StatementPeriod(
                start: decoded.statement.statementPeriodStart,
                end: decoded.statement.statementPeriodEnd,
                evidence: "",
                source: decoded.document.filenameFallbackUsed ? "filename" : "statement_period"
            )
            errors.append(contentsOf: validate(record: &record, statementPeriod: period, defaultCardSuffix: decoded.statement.cardSuffix).map {
                ValidationMessage(code: $0.code, message: $0.message, location: "transactions[\(index)].\($0.location)")
            })
        }

        if !errors.isEmpty {
            throw CLIError(message: "Validation failed with \(errors.count) issue(s)")
        }

        return decoded
    }

    private static func validate(
        record: inout TransactionRecord,
        statementPeriod: StatementPeriod,
        defaultCardSuffix: String?
    ) -> [ValidationMessage] {
        var messages = [ValidationMessage]()

        if let normalized = StatementParser.normalizeTransactionDate(record.transDate, statementPeriod: statementPeriod) {
            record.transDate = normalized
        } else {
            messages.append(.init(code: "invalid_trans_date", message: "Unable to normalize trans_date", location: "trans_date"))
        }

        if let normalized = StatementParser.normalizeTransactionDate(record.postingDate, statementPeriod: statementPeriod) {
            record.postingDate = normalized
        } else {
            messages.append(.init(code: "invalid_posting_date", message: "Unable to normalize posting_date", location: "posting_date"))
        }

        record.description = OCRProcessor.normalizeText(record.description)
        if record.description.isEmpty {
            messages.append(.init(code: "missing_description", message: "Description is required", location: "description"))
        }

        if let normalizedAmount = normalizeAmount(record.amount) {
            record.amount = normalizedAmount
        } else {
            messages.append(.init(code: "invalid_amount", message: "Amount is not a valid decimal", location: "amount"))
        }

        record.debitCredit = record.debitCredit.lowercased()
        if record.debitCredit != "debit" && record.debitCredit != "credit" {
            messages.append(.init(code: "invalid_debit_credit", message: "debit_credit must be debit or credit", location: "debit_credit"))
        }
        let evidenceHasCR = evidenceContainsTrailingCR(record.evidenceText)
        if evidenceHasCR && record.debitCredit != "credit" {
            messages.append(.init(code: "cr_mismatch", message: "evidence_text contains CR but debit_credit is not credit", location: "debit_credit"))
        }
        if !evidenceHasCR && record.debitCredit != "debit" {
            messages.append(.init(code: "cr_mismatch", message: "evidence_text does not contain CR but debit_credit is not debit", location: "debit_credit"))
        }

        if record.sourcePage <= 0 {
            messages.append(.init(code: "invalid_source_page", message: "source_page must be positive", location: "source_page"))
        }

        record.evidenceText = OCRProcessor.normalizeText(record.evidenceText)
        if record.evidenceText.isEmpty {
            messages.append(.init(code: "missing_evidence_text", message: "evidence_text is required", location: "evidence_text"))
        }

        if let currency = record.currency {
            let trimmed = currency.trimmingCharacters(in: .whitespacesAndNewlines)
            record.currency = trimmed.isEmpty ? nil : trimmed
        }

        if record.cardSuffix == nil {
            record.cardSuffix = defaultCardSuffix
        }

        let forbiddenValues = [record.description, record.amount, record.evidenceText]
        if forbiddenValues.contains(where: { $0.lowercased() == "unknown" }) {
            messages.append(.init(code: "synthetic_value", message: "Synthetic placeholder values are not allowed", location: "record"))
        }

        return messages
    }

    private static func normalizeAmount(_ value: String) -> String? {
        let cleaned = value
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "CR", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let decimal = Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }

        let number = NSDecimalNumber(decimal: decimal)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        formatter.groupingSeparator = ""
        return formatter.string(from: number)
    }

    private static func evidenceContainsTrailingCR(_ value: String) -> Bool {
        let lines = value.components(separatedBy: .newlines)
        guard let regex = try? NSRegularExpression(pattern: #"\b\d[\d,]*\.\d{2}\s+CR$"#, options: [.caseInsensitive]) else {
            return false
        }
        return lines.contains { line in
            let range = NSRange(location: 0, length: line.utf16.count)
            return regex.firstMatch(in: line, range: range) != nil
        }
    }
}

enum CSVWriter {
    static let header = "trans_date,posting_date,description,amount,debit_credit,currency,card_suffix,source_page,evidence_text"

    static func write(transactions: [TransactionRecord], to url: URL) throws {
        let rows = transactions.map { record in
            [
                record.transDate,
                record.postingDate,
                record.description,
                record.amount,
                record.debitCredit,
                record.currency ?? "",
                record.cardSuffix ?? "",
                String(record.sourcePage),
                record.evidenceText,
            ]
            .map(csvEscape)
            .joined(separator: ",")
        }

        let content = ([header] + rows).joined(separator: "\n") + "\n"
        try FileIO.writeText(content, to: url)
    }

    private static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"") || value.contains("\n") {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }
}
