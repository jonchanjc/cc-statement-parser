import Foundation

struct CLIError: Error, LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

struct OCRPage: Codable {
    let pageNumber: Int
    let text: String
    let lines: [String]
}

struct StatementPeriod: Codable {
    let start: String
    let end: String
    let evidence: String
    let source: String
}

struct SectionDetection: Codable {
    let startPage: Int
    let startMarkerText: String
    let headerLabelsFound: [String]
    let stopLineText: String
    let stopPage: Int
    let statementPeriodEvidence: String
    let yearSource: String
    let filenameFallbackEvidence: String?
    let cardSuffix: String?
}

struct ValidationMessage: Codable {
    let code: String
    let message: String
    let location: String
}

struct DocumentMetadata: Codable {
    let sourcePath: String
    let pageCount: Int
    let model: String
    let parserVersion: String
    let ollamaHost: String?
    let inputType: String
    let filenameFallbackUsed: Bool
}

struct StatementMetadata: Codable {
    let statementPeriodStart: String
    let statementPeriodEnd: String
    let cardSuffix: String?
}

struct TransactionRecord: Codable {
    var transDate: String
    var postingDate: String
    var description: String
    var amount: String
    var debitCredit: String
    var currency: String?
    var cardSuffix: String?
    var sourcePage: Int
    var evidenceText: String

    enum CodingKeys: String, CodingKey {
        case transDate = "trans_date"
        case postingDate = "posting_date"
        case description
        case amount
        case debitCredit = "debit_credit"
        case currency
        case cardSuffix = "card_suffix"
        case sourcePage = "source_page"
        case evidenceText = "evidence_text"
    }
}

struct StatementOutput: Codable {
    let document: DocumentMetadata
    let statement: StatementMetadata
    let transactions: [TransactionRecord]
    let validation: ValidationContainer
}

struct ValidationContainer: Codable {
    let errors: [ValidationMessage]
    let warnings: [ValidationMessage]
}

struct RejectedTransaction: Codable {
    let index: Int
    let original: TransactionRecord?
    let reasons: [ValidationMessage]
}

struct RunManifest: Codable {
    let sourcePath: String
    let inputFilename: String
    let timestamp: String
    let pageCount: Int
    let modelTag: String
    let ollamaHost: String
    let parserVersion: String
    let filenameFallbackUsed: Bool
}

struct ParseResult {
    let output: StatementOutput
    let rejections: [RejectedTransaction]
    let runDirectory: URL
    let csvURL: URL
}

struct CandidateTransactionRow: Codable {
    let transDateRaw: String
    let postingDateRaw: String
    let descriptionLines: [String]
    let amountRaw: String
    let hasCR: Bool
    let fxLines: [String]
    let sourcePage: Int
    let rawRowText: String
}

struct LLMResponseEnvelope: Codable {
    let response: String?
    let model: String?
    let done: Bool?
}
