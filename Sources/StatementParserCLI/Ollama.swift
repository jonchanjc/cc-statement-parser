import Foundation

enum OllamaClient {
    static func preflight(host: String, model: String) throws {
        guard let url = URL(string: "\(host)/api/tags") else {
            throw CLIError(message: "Invalid Ollama host: \(host)")
        }
        let (_, response, data) = try request(url: url, method: "GET", body: nil)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CLIError(message: "Ollama preflight failed at \(host)")
        }

        if let data,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let models = json["models"] as? [[String: Any]] {
            let known = models.compactMap { $0["name"] as? String }
            if !known.contains(model) {
                throw CLIError(message: "Ollama model not found locally: \(model)")
            }
        }
    }

    static func extractTransactions(
        host: String,
        model: String,
        boundedSectionText: String,
        statementPeriod: StatementPeriod,
        cardSuffix: String?
    ) throws -> (requestPayload: Data, rawResponse: Data, parsed: StatementOutputCandidate) {
        guard let url = URL(string: "\(host)/api/generate") else {
            throw CLIError(message: "Invalid Ollama host: \(host)")
        }

        let payload: [String: Any] = [
            "model": model,
            "stream": false,
            "format": "json",
            "prompt": prompt(
                boundedSectionText: boundedSectionText,
                statementPeriod: statementPeriod,
                cardSuffix: cardSuffix
            ),
        ]

        let requestPayload = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let (responseData, response, _) = try request(url: url, method: "POST", body: requestPayload)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw CLIError(message: "Ollama request failed")
        }

        let envelope = try JSONDecoder.statementParserDecoder().decode(LLMResponseEnvelope.self, from: responseData)
        guard let responseString = envelope.response else {
            throw CLIError(message: "Ollama response did not include a JSON payload")
        }
        guard let innerData = responseString.data(using: .utf8) else {
            throw CLIError(message: "Ollama JSON payload was not UTF-8")
        }
        let parsed = try JSONDecoder.statementParserDecoder().decode(StatementOutputCandidate.self, from: innerData)
        return (requestPayload, responseData, parsed)
    }

    private static func prompt(
        boundedSectionText: String,
        statementPeriod: StatementPeriod,
        cardSuffix: String?
    ) -> String {
        """
        You are extracting bank statement transactions from OCR text.

        Return JSON only. Do not use markdown fences. Do not add commentary.

        Rules:
        - Extract only posted transaction rows from the provided section text.
        - The table columns are TRANS DATE, POSTING DATE, DESCRIPTION, AMOUNT ($).
        - If a row includes trailing CR, debit_credit must be "credit".
        - If trailing CR is absent, debit_credit must be "debit".
        - Preserve OCR evidence text exactly except whitespace normalization.
        - Do not invent values.
        - Do not emit "unknown".
        - Do not include rows after the "Total for card number" line.
        - Use statement period context to help resolve years when dates omit a year.
        - Currency may be null or omitted if not explicit.
        - card_suffix may be "\(cardSuffix ?? "")" if supported by the evidence.

        Required output shape:
        {
          "transactions": [
            {
              "trans_date": "string",
              "posting_date": "string",
              "description": "string",
              "amount": "string",
              "debit_credit": "debit|credit",
              "currency": "string or null",
              "card_suffix": "string or null",
              "source_page": 1,
              "evidence_text": "string"
            }
          ]
        }

        Statement period start: \(statementPeriod.start)
        Statement period end: \(statementPeriod.end)

        Section text:
        \(boundedSectionText)
        """
    }

    private static func request(url: URL, method: String, body: Data?) throws -> (Data, URLResponse, Data?) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 300

        let semaphore = DispatchSemaphore(value: 0)
        var outputData = Data()
        var outputResponse: URLResponse?
        var outputError: Error?

        URLSession.shared.dataTask(with: request) { data, response, error in
            outputData = data ?? Data()
            outputResponse = response
            outputError = error
            semaphore.signal()
        }.resume()

        semaphore.wait()

        if let outputError {
            throw outputError
        }
        guard let outputResponse else {
            throw CLIError(message: "Missing HTTP response")
        }
        return (outputData, outputResponse, body)
    }
}

struct StatementOutputCandidate: Codable {
    let transactions: [TransactionRecord]
}
