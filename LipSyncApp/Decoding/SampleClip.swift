#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import Foundation
import ImageIO

/// The upstream demo is a sequence of already aligned 96px mouth crops.
/// Center-crop it just like the validation transform in Auto-AVSR.
extension MouthClip {
    static func sample(at url: URL) throws -> MouthClip {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              (5...375).contains(CGImageSourceGetCount(source)) else {
            throw DecodeError.server("Run scripts/run-simulator.sh to load the sample clip.")
        }
        var frames = [Data]()
        for index in 0..<CGImageSourceGetCount(source) {
            guard let frame = CGImageSourceCreateImageAtIndex(source, index, nil),
                  frame.width == 96, frame.height == 96,
                  let gray = CGContext(data: nil, width: 88, height: 88, bitsPerComponent: 8,
                                       bytesPerRow: 88, space: CGColorSpaceCreateDeviceGray(),
                                       bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let pixels = gray.data else { throw DecodeError.invalidFrames }
            gray.draw(frame, in: CGRect(x: -4, y: -4, width: 96, height: 96))
            frames.append(Data(bytes: pixels, count: frameSize))
        }
        return MouthClip(frames: frames)
    }
}
#endif
