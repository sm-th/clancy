import CoreGraphics
import Vision

/// Keep pixels in RAM and only compare a small grayscale preview. A tile-based
/// test lets a small change in a block of text count without a whole-frame shift.
struct FrameSignature {
    private static let width = 192
    private static let height = 128
    private let pixels: [UInt8]

    init?(_ image: CGImage) {
        let width = Self.width, height = Self.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        self.pixels = pixels
    }

    func samePreview(as previous: FrameSignature) -> Bool { pixels == previous.pixels }

    func materiallyDiffers(from previous: FrameSignature) -> Bool {
        for row in stride(from: 0, to: Self.height, by: 8) {
            for column in stride(from: 0, to: Self.width, by: 8) {
                var changes = 0
                for y in row..<(row + 8) {
                    for x in column..<(column + 8) {
                        let i = y * Self.width + x
                        if abs(Int(pixels[i]) - Int(previous.pixels[i])) >= 12 {
                            changes += 1
                            if changes >= 4 { return true }
                        }
                    }
                }
            }
        }
        return false
    }
}

/// Where each recognized line sits in the captured window: window points measured from the
/// top-left corner. Short keys keep the stored JSON small; ActivityWatch receives the same shape.
struct ScreenLayout: Codable, Equatable, Sendable {
    struct Line: Codable, Equatable, Sendable {
        let x: Int
        let y: Int
        let w: Int
        let h: Int
        /// Vision's confidence in the recognized string, 0-100.
        let c: Int
        let t: String
    }

    struct Observation: Sendable {
        /// Vision's normalized box: 0-1 on both axes, origin at the bottom-left.
        let box: CGRect
        let confidence: Float
        let text: String
    }

    let w: Int
    let h: Int
    let lines: [Line]

    init(w: Int, h: Int, lines: [Line]) {
        self.w = w
        self.h = h
        self.lines = lines
    }

    init(windowSize size: CGSize, observations: [Observation]) {
        w = Int(size.width.rounded())
        h = Int(size.height.rounded())
        lines = observations.map { observation in
            let box = observation.box
            return Line(x: Int((box.minX * size.width).rounded()),
                        y: Int(((1 - box.maxY) * size.height).rounded()),
                        w: Int((box.width * size.width).rounded()),
                        h: Int((box.height * size.height).rounded()),
                        c: Int((Double(observation.confidence) * 100).rounded()),
                        t: observation.text)
        }
    }
}

struct RecognizedText: Sendable {
    let text: String
    let layout: ScreenLayout
}

enum ScreenText {
    /// `windowSize` is the captured window in points, so boxes stay comparable when the
    /// capture is downscaled or the window moves between displays with different scales.
    static func recognize(_ image: CGImage, windowSize: CGSize) async throws -> RecognizedText {
        try await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = true
            let available = Set(try request.supportedRecognitionLanguages())
            let requested = ["en-US", "ru-RU"].filter { available.contains($0) }
            if !requested.isEmpty { request.recognitionLanguages = requested }
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            let observations = (request.results ?? []).compactMap { result -> ScreenLayout.Observation? in
                guard let candidate = result.topCandidates(1).first else { return nil }
                return .init(box: result.boundingBox, confidence: candidate.confidence, text: candidate.string)
            }
            return RecognizedText(text: observations.map(\.text).joined(separator: "\n"),
                                  layout: ScreenLayout(windowSize: windowSize, observations: observations))
        }.value
    }
}
