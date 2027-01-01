import Foundation
import Metal

@main
struct PillSwarmCheck {
    @MainActor static func main() throws {
        let device = MTLCreateSystemDefaultDevice()!
        let renderer = try PillSwarmRenderer(device: device)

        func render(light: Bool, vertical: Bool = false, motion: Bool = true, dt: Float = 1/30, lost: Float = 0) -> [UInt8] {
            let width = vertical ? 56 : 188, height = vertical ? 188 : 56
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm,
                width: width, height: height, mipmapped: false)
            spec.storageMode = .shared
            spec.usage = .renderTarget
            let output = device.makeTexture(descriptor: spec)!
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = output
            pass.colorAttachments[0].storeAction = .store
            let command = renderer.frame(pass: pass, target: SIMD4(0.85, 1, 0.8, -0.3),
                                         vertical: vertical, lightBackground: light,
                                         reduceMotion: !motion, elapsed: dt, lost: lost)!
            command.commit()
            command.waitUntilCompleted()
            precondition(command.status == .completed)
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            pixels.withUnsafeMutableBytes {
                output.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                                 from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            }
            return pixels
        }

        for light in [false, true] {
            let start = render(light: light)
            for _ in 0..<15 { _ = render(light: light) }
            let horizontal = render(light: light)
            let vertical = render(light: light, vertical: true, dt: 0)
            precondition(start != horizontal && horizontal.max()! > 180)
            var difference = 0
            for y in 0..<56 {
                for x in 0..<188 {
                    let h = (y * 188 + x) * 4
                    let v = (x * 56 + 55 - y) * 4
                    let alpha = horizontal[h + 3]
                    precondition(horizontal[h...h+2].allSatisfy { $0 <= alpha })
                    if x == 0 || y == 0 { precondition(alpha == 0) }
                    difference += abs(Int(alpha) - Int(vertical[v + 3]))
                }
            }
            precondition(difference < 56 * 188, "Side field must be the same swarm rotated clockwise")
            let still = render(light: light, motion: false)
            precondition(still == render(light: light, motion: false))
            precondition(still != render(light: !light, motion: false), "Palette must change while paused")
            // Red minus blue over the whole field. Pixels are BGRA.
            func warmth(_ pixels: [UInt8]) -> Int {
                stride(from: 0, to: pixels.count, by: 4).reduce(0) { $0 + Int(pixels[$1 + 2]) - Int(pixels[$1]) }
            }
            let cool = warmth(still), half = warmth(render(light: light, motion: false, lost: 0.5))
            let red = render(light: light, motion: false, lost: 1)
            precondition(cool < 0 && half > cool && warmth(red) > half && warmth(red) > 0, "Lost face must turn red")
            precondition(red.max()! > 150)
            precondition(render(light: light, motion: false) == still)
        }
        print("Light and dark swarms passed animation, transparency, rotation and Reduce Motion checks")
    }
}
