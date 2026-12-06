import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum FrameJPEG {
    static let byteLimit = 256 * 1024

    static func encode(_ image: CGImage) -> Data? {
        var frame = image
        while true {
            guard let buffer = CFDataCreateMutable(nil, 0),
                  let destination = CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil) else {
                return nil
            }
            let options = [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary
            CGImageDestinationAddImage(destination, frame, options)
            guard CGImageDestinationFinalize(destination) else { return nil }
            if CFDataGetLength(buffer) <= byteLimit { return buffer as Data }

            let width = max(1, frame.width * 3 / 4), height = max(1, frame.height * 3 / 4)
            guard width < frame.width || height < frame.height,
                  let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return nil }
            frame = scaled
        }
    }
}
