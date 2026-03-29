import Foundation

enum StatementParser {
    static let startMarker = "Transactions since your last statement"
    static let requiredHeaders = ["TRANS DATE", "POSTING DATE", "DESCRIPTION", "AMOUNT ($)"]
    private static let headerTokenGroups = [
        ["TRANS", "DATE"],
        ["POSTING", "DATE"],
        ["DESCRIPTION"],
        ["AMOUNT"],
    ]

    static func normalizedOCRDocument(from pages: [OCRPage]) -> String {
        pages.map { page in
            """
            --- PAGE \((page.pageNumber)) ---
            \(page.text)
            """
        }
        .joined(separator: "\n\n")
    }

    static func detectStatementPeriod(pages: [OCRPage], inputPath: String) throws -> (StatementPeriod, filenameFallbackEvidence: String?) {
        if let firstPage = pages.first,
           let period = parseStatementPeriod(in: firstPage.text) {
            return (StatementPeriod(start: period.start, end: period.end, evidence: period.evidence, source: "statement_period"), nil)
        }

        if let fallback = parseDateFromFilename(path: inputPath) {
            let year = Calendar(identifier: .gregorian).component(.year, from: fallback)
            let start = "\(year)-01-01"
            let end = "\(year)-12-31"
            let filename = URL(fileURLWithPath: inputPath).lastPathComponent
            return (
                StatementPeriod(start: start, end: end, evidence: filename, source: "filename"),
                filename
            )
        }

        throw CLIError(message: "Unable to determine statement period from page 1 or filename")
    }

    static func detectSection(pages: [OCRPage], statementPeriod: StatementPeriod, filenameFallbackEvidence: String?) throws -> (boundedText: String, section: SectionDetection) {
        guard let startPage = pages.first(where: { $0.text.contains(startMarker) }) else {
            throw CLIError(message: "Missing transaction section start marker")
        }

        let uppercasedPageText = startPage.text.uppercased()
        for (index, tokenGroup) in headerTokenGroups.enumerated() {
            let hasAllTokens = tokenGroup.allSatisfy { uppercasedPageText.contains($0) }
            if !hasAllTokens {
                throw CLIError(message: "Missing required transaction header: \(requiredHeaders[index])")
            }
        }

        let stopRegex = try NSRegularExpression(pattern: #"Total for card number X{4} X{4} X{4} (\d{4})"#)
        var boundedChunks = [String]()
        var foundStopLine: String?
        var stopPageNumber: Int?
        var cardSuffix: String?

        var started = false
        for page in pages where page.pageNumber >= startPage.pageNumber {
            let lines = page.text.components(separatedBy: .newlines)
            var pageLines = [String]()
            for line in lines {
                if !started {
                    if let range = line.range(of: startMarker) {
                        started = true
                        let fromMarker = String(line[range.lowerBound...])
                        pageLines.append(fromMarker)
                    }
                    continue
                }

                let lineRange = NSRange(location: 0, length: line.utf16.count)
                if let match = stopRegex.firstMatch(in: line, range: lineRange) {
                    foundStopLine = line
                    stopPageNumber = page.pageNumber
                    if let range = Range(match.range(at: 1), in: line) {
                        cardSuffix = String(line[range])
                    }
                    break
                }
                pageLines.append(line)
            }
            if !pageLines.isEmpty {
                boundedChunks.append("=== PAGE \(page.pageNumber) ===\n" + pageLines.joined(separator: "\n"))
            }
            if foundStopLine != nil {
                break
            }
        }

        guard let foundStopLine, let stopPageNumber else {
            throw CLIError(message: "Missing transaction section stop marker")
        }

        let section = SectionDetection(
            startPage: startPage.pageNumber,
            startMarkerText: startMarker,
            headerLabelsFound: requiredHeaders,
            stopLineText: foundStopLine,
            stopPage: stopPageNumber,
            statementPeriodEvidence: statementPeriod.evidence,
            yearSource: statementPeriod.source,
            filenameFallbackEvidence: filenameFallbackEvidence,
            cardSuffix: cardSuffix
        )

        return (boundedChunks.joined(separator: "\n\n"), section)
    }

    static func extractCandidateRows(from boundedText: String) throws -> [CandidateTransactionRow] {
        var rows = [CandidateTransactionRow]()
        var currentPage = 0
        let lines = boundedText.components(separatedBy: .newlines).map {
            OCRProcessor.normalizeText($0)
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.isEmpty {
                index += 1
                continue
            }

            if let page = parsePageMarker(line) {
                currentPage = page
                index += 1
                continue
            }

            if shouldSkipSectionLine(line) {
                index += 1
                continue
            }

            guard let start = parseRowStart(line) else {
                index += 1
                continue
            }

            let transDate = start.transDate
            var postingDate = start.postingDate
            var descriptionLines = [String]()
            var amountRaw: String?
            var fxLines = [String]()
            var rawLines = [line]
            let sourcePage = currentPage

            if !start.trailingText.isEmpty {
                let split = splitInlineFXAndDescription(from: sanitizeLeadingBullet(start.trailingText))
                fxLines.append(contentsOf: split.fxLines)
                descriptionLines.append(contentsOf: split.descriptionLines)
            }

            index += 1

            if postingDate == nil, index < lines.count, let splitPostingDate = parseStandaloneDate(lines[index]) {
                postingDate = splitPostingDate
                rawLines.append(lines[index])
                index += 1
            }

            while index < lines.count {
                let next = lines[index]
                if next.isEmpty {
                    index += 1
                    continue
                }
                if parsePageMarker(next) != nil || isSubtotalLine(next) {
                    break
                }
                if parseRowStart(next) != nil {
                    if amountRaw == nil,
                       let recovered = recoverInterleavedAmount(
                        lines: lines,
                        nextRowIndex: index,
                        descriptionLines: &descriptionLines,
                        fxLines: &fxLines,
                        rawLines: &rawLines
                       ) {
                        amountRaw = recovered.amount
                        index = recovered.resumeIndex
                        break
                    }
                    break
                }
                rawLines.append(next)
                let split = splitInlineFXAndDescription(from: sanitizeLeadingBullet(next))
                if !split.fxLines.isEmpty {
                    fxLines.append(contentsOf: split.fxLines)
                }
                if isFXLine(next) {
                    if split.fxLines.isEmpty {
                        fxLines.append(next)
                    }
                } else if isAmountLine(next) {
                    amountRaw = next
                } else if !shouldSkipSectionLine(next) {
                    if !split.descriptionLines.isEmpty {
                        descriptionLines.append(contentsOf: split.descriptionLines)
                    }
                }
                index += 1
            }

            guard let postingDate else {
                throw CLIError(message: "Failed to determine posting date for row: \(line)")
            }
            guard let amountRaw else {
                throw CLIError(message: "Failed to determine amount for row: \(line)")
            }

            descriptionLines = descriptionLines
                .map(OCRProcessor.normalizeText)
                .filter { !$0.isEmpty }

            rows.append(
                CandidateTransactionRow(
                    transDateRaw: transDate,
                    postingDateRaw: postingDate,
                    descriptionLines: descriptionLines,
                    amountRaw: amountRaw,
                    hasCR: amountRaw.uppercased().contains("CR"),
                    fxLines: fxLines,
                    sourcePage: sourcePage,
                    rawRowText: rawLines.joined(separator: "\n")
                )
            )
        }

        return rows
    }

    private static func recoverInterleavedAmount(
        lines: [String],
        nextRowIndex: Int,
        descriptionLines: inout [String],
        fxLines: inout [String],
        rawLines: inout [String]
    ) -> (amount: String, resumeIndex: Int)? {
        var scanIndex = nextRowIndex + 1

        while scanIndex < lines.count {
            let line = lines[scanIndex]
            if line.isEmpty {
                scanIndex += 1
                continue
            }
            if parsePageMarker(line) != nil || isSubtotalLine(line) || parseRowStart(line) != nil {
                return nil
            }

            rawLines.append(line)
            let split = splitInlineFXAndDescription(from: sanitizeLeadingBullet(line))
            if !split.fxLines.isEmpty {
                fxLines.append(contentsOf: split.fxLines)
            }
            if isFXLine(line) {
                if split.fxLines.isEmpty {
                    fxLines.append(line)
                }
            } else if isAmountLine(line) {
                return (line, nextRowIndex)
            } else if !shouldSkipSectionLine(line) {
                if !split.descriptionLines.isEmpty {
                    descriptionLines.append(contentsOf: split.descriptionLines)
                }
            }

            scanIndex += 1
        }

        return nil
    }

    static func buildTransactionRecords(
        from rows: [CandidateTransactionRow],
        cardSuffix: String?
    ) -> [TransactionRecord] {
        rows.map { row in
            var currency: String?
            if row.fxLines.contains(where: { $0.uppercased().contains("USD") }) {
                currency = "USD"
            }

            return TransactionRecord(
                transDate: row.transDateRaw,
                postingDate: row.postingDateRaw,
                description: row.descriptionLines.joined(separator: " "),
                amount: row.amountRaw,
                debitCredit: row.hasCR ? "credit" : "debit",
                currency: currency,
                cardSuffix: cardSuffix,
                sourcePage: row.sourcePage,
                evidenceText: OCRProcessor.normalizeText(row.rawRowText)
            )
        }
    }

    static func parseStatementPeriod(in text: String) -> (start: String, end: String, evidence: String)? {
        let pattern = #"Statement period\s+([A-Za-z]{3,}\.?\s+\d{1,2},\s+\d{4})\s*-\s*([A-Za-z]{3,}\.?\s+\d{1,2},\s+\d{4})"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsrange = NSRange(location: 0, length: text.utf16.count)
        guard let match = regex.firstMatch(in: text, range: nsrange),
              let startRange = Range(match.range(at: 1), in: text),
              let endRange = Range(match.range(at: 2), in: text),
              let fullRange = Range(match.range(at: 0), in: text)
        else {
            return nil
        }

        let startText = String(text[startRange])
        let endText = String(text[endRange])
        guard let startDate = parseLooseDate(startText),
              let endDate = parseLooseDate(endText) else {
            return nil
        }
        return (isoDate(startDate), isoDate(endDate), String(text[fullRange]))
    }

    static func parseDateFromFilename(path: String) -> Date? {
        let filename = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let formats = [
            "MMMM d, yyyy",
            "MMM d, yyyy",
            "yyyy-MM-dd",
            "MM-dd-yyyy",
            "MM_dd_yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: filename) {
                return date
            }
        }

        let regex = try? NSRegularExpression(pattern: #"(20\d{2})"#)
        let nsrange = NSRange(location: 0, length: filename.utf16.count)
        if let match = regex?.firstMatch(in: filename, range: nsrange),
           let range = Range(match.range(at: 1), in: filename),
           let year = Int(filename[range]) {
            var components = DateComponents()
            components.calendar = Calendar(identifier: .gregorian)
            components.year = year
            components.month = 1
            components.day = 1
            return components.date
        }
        return nil
    }

    static func normalizeTransactionDate(_ value: String, statementPeriod: StatementPeriod) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if isoDateRegex.matches(trimmed) {
            return trimmed
        }

        guard let dayMonth = parseLooseMonthDay(trimmed),
              let start = parseISODateComponents(statementPeriod.start),
              let end = parseISODateComponents(statementPeriod.end) else {
            return nil
        }

        if start.year == end.year {
            guard compareMonthDay((dayMonth.month, dayMonth.day), (start.month, start.day)) != .orderedAscending,
                  compareMonthDay((dayMonth.month, dayMonth.day), (end.month, end.day)) != .orderedDescending else {
                return nil
            }
            return String(format: "%04d-%02d-%02d", start.year, dayMonth.month, dayMonth.day)
        }

        if compareMonthDay((dayMonth.month, dayMonth.day), (start.month, start.day)) != .orderedAscending {
            return String(format: "%04d-%02d-%02d", start.year, dayMonth.month, dayMonth.day)
        }

        if compareMonthDay((dayMonth.month, dayMonth.day), (end.month, end.day)) != .orderedDescending {
            return String(format: "%04d-%02d-%02d", end.year, dayMonth.month, dayMonth.day)
        }

        return nil
    }

    private static let isoFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let isoDateRegex = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)

    private static func parseLooseDate(_ text: String) -> Date? {
        let formats = [
            "MMM d, yyyy",
            "MMMM d, yyyy",
            "MMM. d, yyyy",
            "MMMM. d, yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: text.replacingOccurrences(of: "Sept.", with: "Sep.")) {
                return date
            }
        }
        return nil
    }

    private static func parseLooseMonthDay(_ text: String) -> (month: Int, day: Int)? {
        let cleaned = normalizeDateSpacing(text)
            .replacingOccurrences(of: ".", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let monthMap: [String: Int] = [
            "jan": 1, "january": 1,
            "feb": 2, "february": 2,
            "mar": 3, "march": 3,
            "apr": 4, "april": 4,
            "may": 5,
            "jun": 6, "june": 6,
            "jul": 7, "july": 7,
            "aug": 8, "august": 8,
            "sep": 9, "sept": 9, "september": 9,
            "oct": 10, "october": 10,
            "nov": 11, "november": 11,
            "dec": 12, "december": 12,
        ]

        let monthDayParts = cleaned.split(separator: " ")
        if monthDayParts.count == 2,
           let month = monthMap[String(monthDayParts[0]).lowercased()],
           let day = Int(monthDayParts[1]) {
            return (month, day)
        }

        let slashParts = cleaned.split(separator: "/")
        if slashParts.count == 2,
           let month = Int(slashParts[0]),
           let day = Int(slashParts[1]) {
            return (month, day)
        }

        return nil
    }

    private static func isoDate(_ date: Date) -> String {
        isoFormatter.string(from: date)
    }

    private static func parseISODateComponents(_ value: String) -> (year: Int, month: Int, day: Int)? {
        let parts = value.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }
        return (year, month, day)
    }

    private static func compareMonthDay(_ lhs: (Int, Int), _ rhs: (Int, Int)) -> ComparisonResult {
        if lhs.0 != rhs.0 {
            return lhs.0 < rhs.0 ? .orderedAscending : .orderedDescending
        }
        if lhs.1 != rhs.1 {
            return lhs.1 < rhs.1 ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }

    private static func parsePageMarker(_ line: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"^=== PAGE (\d+) ===$"#) else {
            return nil
        }
        let range = NSRange(location: 0, length: line.utf16.count)
        guard let match = regex.firstMatch(in: line, range: range),
              let pageRange = Range(match.range(at: 1), in: line)
        else {
            return nil
        }
        return Int(line[pageRange])
    }

    private static func shouldSkipSectionLine(_ line: String) -> Bool {
        let upper = line.uppercased()
        return upper == startMarker.uppercased()
            || upper == "DATE"
            || upper == "TRANS POSTING"
            || upper == "DESCRIPTION"
            || upper == "AMOUNT (S)"
            || upper == "AMOUNT ($)"
            || upper.hasPrefix("CARD NUMBER:")
    }

    private static func isSubtotalLine(_ line: String) -> Bool {
        line.uppercased().hasPrefix("SUBTOTAL FOR ")
    }

    private static func isFXLine(_ line: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"^[•&@*]?\s*(USD|CAD|EUR|GBP)\s+\d+\.\d+@\d"#, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(location: 0, length: line.utf16.count)
        return regex.firstMatch(in: line, range: range) != nil
    }

    private static func splitInlineFXAndDescription(from line: String) -> (fxLines: [String], descriptionLines: [String]) {
        let cleaned = OCRProcessor.normalizeText(line)
        guard !cleaned.isEmpty else {
            return ([], [])
        }
        let parts = cleaned.split(separator: " ").map(String.init)
        let currencies = Set(["USD", "CAD", "EUR", "GBP"])

        if parts.count >= 4,
           Int(parts[0]) != nil,
           currencies.contains(parts[1].uppercased()),
           parts[2].contains("@") {
            let fxLine = [parts[0], parts[1], parts[2]].joined(separator: " ")
            let description = normalizeDescriptionLine(parts.dropFirst(3).joined(separator: " "))
            return ([fxLine], description.isEmpty ? [] : [description])
        }

        if parts.count >= 3,
           currencies.contains(parts[0].uppercased()),
           parts[1].contains("@") {
            let fxLine = [parts[0], parts[1]].joined(separator: " ")
            let description = normalizeDescriptionLine(parts.dropFirst(2).joined(separator: " "))
            return ([fxLine], description.isEmpty ? [] : [description])
        }

        let description = normalizeDescriptionLine(cleaned)
        return ([], description.isEmpty ? [] : [description])
    }

    private static func isAmountLine(_ line: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"^\$?[\d,]+\.\d{2}(?:\s+CR)?$"#, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(location: 0, length: line.utf16.count)
        return regex.firstMatch(in: line, range: range) != nil
    }

    private static func parseStandaloneDate(_ line: String) -> String? {
        let normalized = normalizeDateSpacing(line)
        guard let regex = try? NSRegularExpression(pattern: #"^(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?\s+\d{1,2}$"#, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(location: 0, length: normalized.utf16.count)
        guard regex.firstMatch(in: normalized, range: range) != nil else {
            return nil
        }
        return OCRProcessor.normalizeText(normalized)
    }

    private static func sanitizeLeadingBullet(_ line: String) -> String {
        normalizeDateSpacing(line)
            .replacingOccurrences(of: #"^[•&@*]+\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^g(?:[\]\)°])?\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
    }

    private static func normalizeDescriptionLine(_ line: String) -> String {
        var cleaned = OCRProcessor.normalizeText(line)
        cleaned = cleaned.replacingOccurrences(
            of: #"^(?:[@*&•°¬∞]+\s*)+"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"^g(?=\s+[A-Z0-9])\s*"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"^(?:[@*&•°¬∞]+\s*)+"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"^[^A-Za-z0-9]+"#,
            with: "",
            options: .regularExpression
        )
        cleaned = cleaned.replacingOccurrences(
            of: #"[^A-Za-z0-9\s&*#'./,:()\-]+"#,
            with: " ",
            options: .regularExpression
        )
        return OCRProcessor.normalizeText(cleaned)
    }

    private static func parseRowStart(_ line: String) -> (transDate: String, postingDate: String?, trailingText: String)? {
        let normalized = normalizeDateSpacing(line)
        let pattern = #"^\s*((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?\s+\d{1,2})\s+((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?\s+\d{1,2})(?:\s+(.*))?$"#
        let singlePattern = #"^\s*((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?\s+\d{1,2})(?:\s+(.*))?$"#

        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(location: 0, length: normalized.utf16.count)
            if let match = regex.firstMatch(in: normalized, range: range),
               let transRange = Range(match.range(at: 1), in: normalized),
               let postRange = Range(match.range(at: 2), in: normalized) {
                let trailing: String
                if let trailingRange = Range(match.range(at: 3), in: normalized) {
                    trailing = String(normalized[trailingRange])
                } else {
                    trailing = ""
                }
                return (String(normalized[transRange]), String(normalized[postRange]), trailing)
            }
        }

        if let regex = try? NSRegularExpression(pattern: singlePattern, options: [.caseInsensitive]) {
            let range = NSRange(location: 0, length: normalized.utf16.count)
            if let match = regex.firstMatch(in: normalized, range: range),
               let transRange = Range(match.range(at: 1), in: normalized) {
                let trailing: String
                if let trailingRange = Range(match.range(at: 2), in: normalized) {
                    trailing = String(normalized[trailingRange])
                } else {
                    trailing = ""
                }
                return (String(normalized[transRange]), nil, trailing)
            }
        }

        return nil
    }

    private static func normalizeDateSpacing(_ line: String) -> String {
        line.replacingOccurrences(
            of: #"((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Sept|Oct|Nov|Dec)\.?)\s*(\d{1,2})"#,
            with: "$1 $2",
            options: [.regularExpression, .caseInsensitive]
        )
    }
}

private extension NSRegularExpression {
    func matches(_ string: String) -> Bool {
        let range = NSRange(location: 0, length: string.utf16.count)
        return firstMatch(in: string, range: range) != nil
    }
}
