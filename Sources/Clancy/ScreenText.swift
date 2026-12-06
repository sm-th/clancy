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

enum ScreenText {
    static func recognize(_ image: CGImage) async throws -> String {
        try await Task.detached(priority: .utility) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.automaticallyDetectsLanguage = true
            let available = Set(try request.supportedRecognitionLanguages())
            let requested = ["en-US", "ru-RU"].filter { available.contains($0) }
            if !requested.isEmpty { request.recognitionLanguages = requested }
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }.value
    }
}
