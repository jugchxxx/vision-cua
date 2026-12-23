import Foundation
import CoreGraphics
import Vision

/// One recognized text line, positioned in full-window normalized 0..1000 coordinates
/// (top-left origin) so it can be fed straight back into `act` clicks.
struct OCRLine {
    let text: String
    let bboxNorm: [Int]     // [x1, y1, x2, y2] in 0..1000 of the target window
    let center: [Int]       // [cx, cy] in 0..1000 of the target window
    let confidence: Double

    func toJSON() -> JSONValue {
        return .object([
            "text": .string(text),
            "bbox_norm": .array(bboxNorm.map { .int($0) }),
            "center": .array(center.map { .int($0) }),
            "confidence": .double(confidence)
        ])
    }
}

/// Native macOS Vision OCR (VNRecognizeTextRequest) tuned for fast, local UI text extraction.
enum VisionOCR {
    struct Result {
        let lines: [OCRLine]
        let languages: [String]
        let ocrMs: Int
    }

    private static func upscaled(_ image: CGImage, factor: CGFloat) -> CGImage? {
        let w = max(1, Int((CGFloat(image.width) * factor).rounded()))
        let h = max(1, Int((CGFloat(image.height) * factor).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Runs Vision OCR on `image` (already cropped to `regionNorm`, a sub-rect of the target window in
    /// top-left normalized 0..1 coordinates). Returns lines mapped back into 0..1000 window coordinates.
    static func recognize(
        image: CGImage,
        regionNorm: CGRect,
        languages: [String]?,
        languageCorrection: Bool
    ) throws -> Result {
        let t0 = CFAbsoluteTimeGetCurrent()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = languageCorrection
        // Do NOT enable automaticallyDetectsLanguage: on macOS 27 it makes VNRecognizeTextRequest ~300x slower
        // (measured 49s vs 148ms for the same frame). Explicit recognitionLanguages is fast and accurate.
        request.automaticallyDetectsLanguage = false

        let supported = (try? request.supportedRecognitionLanguages()) ?? ["en-US"]
        let requested = languages ?? ["ru-RU", "en-US"]
        let valid = requested.filter { supported.contains($0) }
        let resolved: [String]
        if valid.isEmpty {
            resolved = supported.contains("en-US") ? ["en-US"] : Array(supported.prefix(1))
        } else {
            resolved = valid
        }
        request.recognitionLanguages = resolved

        // Tiny crops (e.g. one numeric inspector row) benefit noticeably from a 2x upscale before OCR.
        var ocrImage = image
        let maxDim = max(image.width, image.height)
        if maxDim > 0 && maxDim < 900 {
            let factor = min(2.0, 1800.0 / CGFloat(maxDim))
            if factor > 1.05, let up = upscaled(image, factor: factor) {
                ocrImage = up
            }
        }

        let handler = VNImageRequestHandler(cgImage: ocrImage, options: [:])
        try handler.perform([request])

        var lines: [OCRLine] = []
        for observation in (request.results ?? []) {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }
            // Vision boundingBox is normalized with bottom-left origin (y=0 at bottom).
            // Convert to top-left origin and map from the OCR crop into full-window coordinates.
            let bb = observation.boundingBox
            let x1 = regionNorm.minX + bb.minX * regionNorm.width
            let x2 = regionNorm.minX + bb.maxX * regionNorm.width
            let y1 = regionNorm.minY + (1.0 - bb.maxY) * regionNorm.height
            let y2 = regionNorm.minY + (1.0 - bb.minY) * regionNorm.height
            let clamp = { (v: Double) -> Int in max(0, min(1000, Int((v * 1000.0).rounded()))) }
            let bx1 = clamp(x1), bx2 = clamp(x2), by1 = clamp(y1), by2 = clamp(y2)
            let cx = clamp((x1 + x2) / 2.0), cy = clamp((y1 + y2) / 2.0)
            lines.append(OCRLine(
                text: text,
                bboxNorm: [bx1, by1, bx2, by2],
                center: [cx, cy],
                confidence: (Double(candidate.confidence) * 1000.0).rounded() / 1000.0
            ))
        }
        lines.sort { a, b in
            if abs(a.bboxNorm[1] - b.bboxNorm[1]) > 25 { return a.bboxNorm[1] < b.bboxNorm[1] }
            return a.bboxNorm[0] < b.bboxNorm[0]
        }
        let ms = Int(((CFAbsoluteTimeGetCurrent() - t0) * 1000.0).rounded())
        return Result(lines: lines, languages: resolved, ocrMs: ms)
    }
}
