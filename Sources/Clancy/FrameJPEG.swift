import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FrameJPEG {
    private static let maxEdge = 768
    private static let byteLimit = 48 * 1024

    static func encode(_ image: CGImage) -> Data? {
        let sourceEdge = max(image.width, image.height)
        var edge = min(sourceEdge, maxEdge)
        let options = [kCGImageDestinationLossyCompressionQuality: 0.45] as CFDictionary
        while true {
            guard let frame = resize(image, from: sourceEdge, to: edge),
                  let buffer = CFDataCreateMutable(nil, 0),
                  let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(destination, frame, options)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if CFDataGetLength(buffer) <= byteLimit { return buffer as Data }
            guard edge > 1 else { return nil }
            edge = max(1, edge * 3 / 4)
        }
    }

    private static func resize(_ image: CGImage, from sourceEdge: Int, to edge: Int) -> CGImage? {
        if edge == sourceEdge { return image }
        let width = max(1, image.width * edge / sourceEdge)
        let height = max(1, image.height * edge / sourceEdge)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}
