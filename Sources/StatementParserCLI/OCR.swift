import AppKit
import Foundation
import ImageIO
import PDFKit
import Vision

enum OCRProcessor {
    static func extractPages(from inputPath: String) throws -> [OCRPage] {
        let type = try FileIO.inputType(for: inputPath)
        switch type {
        case "pdf":
            return try extractPDFPages(from: inputPath)
        case "image":
            return [try extractImagePage(from: inputPath, pageNumber: 1)]
        default:
            throw CLIError(message: "Unsupported input type")
        }
    }

    static func renderPDFPages(from inputPath: String) throws -> [CGImage] {
        let url = URL(fileURLWithPath: inputPath)
        guard let document = PDFDocument(url: url) else {
            throw CLIError(message: "Failed to open PDF: \(inputPath)")
        }

        return try (0..<document.pageCount).map { index in
            guard let page = document.page(at: index) else {
                throw CLIError(message: "Missing PDF page at index \(index)")
            }
            return try render(page: page)
        }
    }

    private static func extractPDFPages(from inputPath: String) throws -> [OCRPage] {
        let images = try renderPDFPages(from: inputPath)
        return try images.enumerated().map { offset, image in
            let result = try recognize(cgImage: image, pageNumber: offset + 1)
            return OCRPage(pageNumber: offset + 1, text: normalizeText(result.joined(separator: "\n")), lines: result)
        }
    }

    private static func extractImagePage(from inputPath: String, pageNumber: Int) throws -> OCRPage {
        let url = URL(fileURLWithPath: inputPath) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw CLIError(message: "Failed to load image: \(inputPath)")
        }

        let lines = try recognize(cgImage: image, pageNumber: pageNumber)
        return OCRPage(pageNumber: pageNumber, text: normalizeText(lines.joined(separator: "\n")), lines: lines)
    }

    private static func recognize(cgImage: CGImage, pageNumber: Int) throws -> [String] {
        var observations = [VNRecognizedTextObservation]()
        var requestError: Error?
        let request = VNRecognizeTextRequest { request, error in
            requestError = error
            observations = (request.results as? [VNRecognizedTextObservation]) ?? []
        }
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US", "en-CA"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        if let requestError {
            throw requestError
        }

        let sorted = observations.sorted {
            let lhsY = $0.boundingBox.minY
            let rhsY = $1.boundingBox.minY
            if abs(lhsY - rhsY) > 0.01 {
                return lhsY > rhsY
            }
            return $0.boundingBox.minX < $1.boundingBox.minX
        }

        let lines = sorted.compactMap { observation in
            observation.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }

        if lines.isEmpty {
            throw CLIError(message: "Vision OCR produced no usable text for page \(pageNumber)")
        }

        return lines
    }

    private static func render(page: PDFPage) throws -> CGImage {
        let pageRect = page.bounds(for: .mediaBox)
        let targetSize = CGSize(width: max(pageRect.width * 2.0, 1200), height: max(pageRect.height * 2.0, 1200))
        let thumbnail = page.thumbnail(of: targetSize, for: .mediaBox)

        guard let cgImage = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw CLIError(message: "Failed to create CGImage from PDF thumbnail")
        }
        return cgImage
    }

    static func normalizeText(_ text: String) -> String {
        text
            .components(separatedBy: .newlines)
            .map { line in
                line
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}
