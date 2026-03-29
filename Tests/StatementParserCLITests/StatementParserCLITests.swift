import XCTest
@testable import StatementParserCLI

final class StatementParserCLITests: XCTestCase {
    func testParsesStatementPeriod() {
        let text = """
        Some header
        Statement period Aug. 7, 2025 - Sep. 6, 2025
        Footer
        """

        let period = StatementParser.parseStatementPeriod(in: text)
        XCTAssertEqual(period?.start, "2025-08-07")
        XCTAssertEqual(period?.end, "2025-09-06")
    }

    func testNormalizesMonthDayAgainstStatementPeriod() {
        let period = StatementPeriod(
            start: "2025-08-07",
            end: "2025-09-06",
            evidence: "Statement period Aug. 7, 2025 - Sep. 6, 2025",
            source: "statement_period"
        )

        XCTAssertEqual(StatementParser.normalizeTransactionDate("Aug 8", statementPeriod: period), "2025-08-08")
        XCTAssertEqual(StatementParser.normalizeTransactionDate("Sep 5", statementPeriod: period), "2025-09-05")
    }

    func testDetectsSectionStartAndStop() throws {
        let pages = [
            OCRPage(pageNumber: 1, text: "Statement period Aug. 7, 2025 - Sep. 6, 2025", lines: []),
            OCRPage(
                pageNumber: 3,
                text: """
                Transactions since your last statement
                TRANS DATE
                POSTING DATE
                DESCRIPTION
                AMOUNT ($)
                Aug 8 Aug 9 TEST TX 12.34
                """,
                lines: []
            ),
            OCRPage(
                pageNumber: 4,
                text: """
                Sep 1 Sep 2 OTHER TX 50.00 CR
                Total for card number XXXX XXXX XXXX 1111 62.34
                """,
                lines: []
            ),
        ]

        let period = StatementPeriod(
            start: "2025-08-07",
            end: "2025-09-06",
            evidence: "Statement period Aug. 7, 2025 - Sep. 6, 2025",
            source: "statement_period"
        )

        let result = try StatementParser.detectSection(pages: pages, statementPeriod: period, filenameFallbackEvidence: nil)
        XCTAssertEqual(result.section.startPage, 3)
        XCTAssertEqual(result.section.stopPage, 4)
        XCTAssertEqual(result.section.cardSuffix, "1111")
        XCTAssertTrue(result.boundedText.contains("TEST TX"))
        XCTAssertFalse(result.boundedText.contains("Total for card number"))
    }

    func testExtractsDeterministicRowsIncludingFXAndSplitDateLines() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Dec. 16 Dec. 17
        & USD 555.82@1.460400849
        811.72
        SAMPLE DIGITAL SERVICE
        REGION ONE
        SAMPLE CITY
        Jan. 1
        Jan. 2
        SAMPLE TRANSIT
        SAMPLE TOWN ST
        62.15
        Subtotal for SAMPLE CUSTOMER
        1,481.65
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].transDateRaw, "Dec. 16")
        XCTAssertEqual(rows[0].postingDateRaw, "Dec. 17")
        XCTAssertEqual(rows[0].amountRaw, "811.72")
        XCTAssertEqual(rows[0].fxLines, ["& USD 555.82@1.460400849"])
        XCTAssertEqual(rows[0].descriptionLines, ["SAMPLE DIGITAL SERVICE", "REGION ONE", "SAMPLE CITY"])
        XCTAssertEqual(rows[1].transDateRaw, "Jan. 1")
        XCTAssertEqual(rows[1].postingDateRaw, "Jan. 2")
        XCTAssertEqual(rows[1].descriptionLines, ["SAMPLE TRANSIT", "SAMPLE TOWN ST"])
    }

    func testExtractsRowsWhenAmountAppearsAfterNextRowStartDueToOCROrdering() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Jan. 17 Jan. 17
        g SAMPLEAPP.SUBSCRIPTION
        Jan. 18 Jan. 20
        000-000-0000 ST
        1.46
        @ Sample Audio REF12345 Example.com/billST
        15.70
        Subtotal for SAMPLE CUSTOMER
        17.16
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].transDateRaw, "Jan. 17")
        XCTAssertEqual(rows[0].postingDateRaw, "Jan. 17")
        XCTAssertEqual(rows[0].descriptionLines, ["SAMPLEAPP.SUBSCRIPTION", "000-000-0000 ST"])
        XCTAssertEqual(rows[0].amountRaw, "1.46")
        XCTAssertEqual(rows[1].transDateRaw, "Jan. 18")
        XCTAssertEqual(rows[1].postingDateRaw, "Jan. 20")
        XCTAssertEqual(rows[1].descriptionLines, ["Sample Audio REF12345 Example.com/billST"])
        XCTAssertEqual(rows[1].amountRaw, "15.70")
    }

    func testSanitizesRewardMarkersAndOCRGarbageFromDescriptions() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Jan. 14 Jan. 15 @° SAMPLE UTILITY SERVICE SAMPLE CITY ST
        6.23
        Jan. 17 Jan. 17
        g SAMPLEAPP.SUBSCRIPTION
        1.46
        Subtotal for SAMPLE CUSTOMER
        7.69
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].descriptionLines, ["SAMPLE UTILITY SERVICE SAMPLE CITY ST"])
        XCTAssertEqual(rows[1].descriptionLines, ["SAMPLEAPP.SUBSCRIPTION"])
    }

    func testExtractsRowsWhenPostingDateHasNoSpaceBeforeDay() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Jun. 28 Jun.30
        & Sample Music REF00001
        Sampletown ST
        14.34
        Subtotal for SAMPLE CUSTOMER
        14.34
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].transDateRaw, "Jun. 28")
        XCTAssertEqual(rows[0].postingDateRaw, "Jun. 30")
        XCTAssertEqual(rows[0].descriptionLines, ["Sample Music REF00001", "Sampletown ST"])
        XCTAssertEqual(rows[0].amountRaw, "14.34")
    }

    func testSanitizesLeadingGarbagePrefixesFromDescriptions() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Jun. 27 Jun. 30
        ¬Æ SAMPLE MOBILE ******1111
        000-000-0000 ST
        141.59
        Aug. 20 Aug. 21
        g] SAMPLE TOLL-PRE AUTH
        SAMPLEVILLE ST
        37.93
        Subtotal for SAMPLE CUSTOMER
        179.52
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].descriptionLines, ["SAMPLE MOBILE ******1111", "000-000-0000 ST"])
        XCTAssertEqual(rows[1].descriptionLines, ["SAMPLE TOLL-PRE AUTH", "SAMPLEVILLE ST"])
    }

    func testRemovesBrokenSymbolNoiseInsideDescriptions() throws {
        let bounded = """
        === PAGE 3 ===
        Transactions since your last statement
        DATE
        TRANS POSTING
        DATE
        DESCRIPTION
        AMOUNT (S)
        Oct. 28 Oct. 29
        Sample Music -†-ó-í¡=±-ï-û-∂¬-í/2
        Sampletown ST
        14.34
        Subtotal for SAMPLE CUSTOMER
        14.34
        """

        let rows = try StatementParser.extractCandidateRows(from: bounded)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].descriptionLines, ["Sample Music - - /2", "Sampletown ST"])
    }

    func testNormalizesDebitCreditAmountAndCardSuffix() {
        let records = [
            TransactionRecord(
                transDate: "Aug 8",
                postingDate: "Aug 9",
                description: "Sample Cafe",
                amount: "$12.34 CR",
                debitCredit: "credit",
                currency: nil,
                cardSuffix: nil,
                sourcePage: 3,
                evidenceText: "Aug 8 Aug 9 Sample Cafe 12.34 CR"
            ),
            TransactionRecord(
                transDate: "Aug 10",
                postingDate: "Aug 11",
                description: "Sample Market",
                amount: "$20.00",
                debitCredit: "debit",
                currency: nil,
                cardSuffix: nil,
                sourcePage: 3,
                evidenceText: "Aug 10 Aug 11 Sample Market 20.00"
            ),
        ]

        let period = StatementPeriod(
            start: "2025-08-07",
            end: "2025-09-06",
            evidence: "Statement period Aug. 7, 2025 - Sep. 6, 2025",
            source: "statement_period"
        )

        let result = Validator.buildOutput(
            records: records,
            sourcePath: "/tmp/input.pdf",
            pageCount: 4,
            model: "deterministic-parser",
            ollamaHost: "",
            inputType: "pdf",
            statementPeriod: period,
            cardSuffix: "1111"
        )

        XCTAssertEqual(result.0.transactions.count, 2)
        XCTAssertEqual(result.0.transactions[0].amount, "12.34")
        XCTAssertEqual(result.0.transactions[0].cardSuffix, "1111")
        XCTAssertEqual(result.0.transactions[1].debitCredit, "debit")
        XCTAssertTrue(result.1.isEmpty)
    }
}
