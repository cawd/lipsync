import Metal
import Testing
import simd
@testable import LipSyncCore

/// Exercise the production shader, projection, index buffer and depth test
/// without a window, camera entitlement or stored face data.
@MainActor
struct TongueRenderTests {
    private let size = 384

    @Test func shadingDampsDepthStepsWithoutFreezingExpressions() {
        var lighting = SkinLighting()
        lighting.begin(count: 1, time: 0)
        _ = lighting.shade(0, normal: [0,0,1], curvature: 0)
        var peak: Float = 0
        for tick in 1...60 {
            // Four render frames per depth sample. Alternating tiny
            // slopes also perturb the one-ring concavity estimate.
            lighting.begin(count: 1, time: Double(tick) / 60)
            let sign: Float = ((tick - 1) / 4).isMultiple(of: 2) ? 1 : -1
            let result = lighting.shade(0, normal: [0, sign * 0.06, 1], curvature: sign * 0.1)
            peak = max(peak, abs(result.y))
            #expect(abs(result.w) < 0.06)
        }
        #expect(peak < 0.035)
        lighting.begin(count: 1, time: 1 + 1.0 / 60)
        let opened = lighting.shade(0, normal: [0,1,1], curvature: 0.3)
        #expect(opened.y > 0.45)
        lighting.begin(count: 1, time: 1 + 1.0 / 60)
        #expect(lighting.shade(0, normal: .zero, curvature: 0) == opened)
        lighting.begin(count: 1, time: 2)
        #expect(lighting.shade(0, normal: [0,0,1], curvature: 0) == [0,0,1,0])
    }

    /// Four panels surrounding a rectangular opening. Moving the right edge
    /// across the opening simulates occlusion by the measured face surface.
    private func face(x: Float = 0.5, y: Float = 0.5, edge: Float = 0.018,
                      gap: Float = 0.014, extended: Bool = false, occluded: Bool = false,
                      notch: Float = 0) -> FaceFrame {
        var vertices = [SIMD3<Float>](repeating: .zero, count: TongueMesh.faceCount)
        let lower = -0.030 - gap * 0.5, upper = -0.030 + gap * 0.5
        vertices[24] = [0, upper, 0.059]
        vertices[25] = [0, lower, 0.057]
        var indices = [UInt16]()
        func quad(_ left: Float, _ right: Float, _ bottom: Float, _ top: Float) {
            let i = UInt16(indices.count / 6 * 4)
            vertices[Int(i)] = [left, bottom, 0.060]
            vertices[Int(i+1)] = [right, bottom, 0.060]
            vertices[Int(i+2)] = [right, top, 0.060]
            vertices[Int(i+3)] = [left, top, 0.060]
            indices += [i, i+1, i+2, i, i+2, i+3]
        }
        quad(-0.07, 0.07, upper, 0.09)
        quad(-0.07, 0.07, -0.09, lower)
        quad(-0.07, -0.018, lower, upper)
        quad(edge, 0.07, lower, upper)
        // This lip corner sits behind the estimated depth of the tongue.
        for i in 12...15 { vertices[i].z = 0.042 }
        var shapes: [String: Float] = [
            "internalTongueVisible": 1, "internalTongueX": x, "internalTongueY": y,
            "internalTongueWidth": 0.48, "internalTongueHeight": 0.46, "tongueOut": 0.31
        ]
        for i in 0..<TongueMesh.profileCount {
            let x = Float(i) / Float(TongueMesh.profileCount - 1) * 2 - 1
            shapes[TongueMesh.topKey(i)] = y + 0.23 - 0.17 * x * x + 0.04 * x
            shapes[TongueMesh.bottomKey(i)] = y - 0.23 + 0.05 * x * x
        }
        shapes[TongueMesh.topKey(TongueMesh.profileCount / 2)] = y + 0.23 - notch
        if extended {
            shapes["tongueOut"] = 0.9
            shapes["opticalTongueVisible"] = 1
            shapes["opticalTongueX"] = 0.6
            shapes["opticalTongueWidth"] = 0.5
            shapes["opticalTongueDrop"] = 1
            shapes["tongueReach"] = 0.06
        }
        if occluded { shapes["mouthOccluded"] = 1 }
        return FaceFrame(timestamp: 1, isTracked: true, pose: matrix_identity_float4x4,
                         shapes: shapes, vertices: vertices, indices: indices)
    }

    /// A shared topology for a lip rim or eyelid. The opening slants across
    /// the face, so even a fully shut lid has nonzero vertical extent.
    private func aperture(gap: Float, eye: Bool = false, fill: Bool = true) -> FaceFrame {
        let center: SIMD3<Float> = eye ? [0.03,0.02,0.05] : [0,-0.03,0.06]
        var vertices = [SIMD3<Float>](repeating: center, count: eye ? 48 : TongueMesh.faceCount)
        var indices = [UInt16]()
        let ring = (0..<16).map { UInt16($0 == 4 ? 24 : $0 == 12 ? 25 : $0) }
        for i in 0..<16 {
            let phase = Float(i) * .pi / 8
            let x = (eye ? 0.014 : 0.023) * cos(phase)
            vertices[Int(ring[i])] = center + SIMD3(x, 0.18 * x + 0.5 * gap * sin(phase), 0)
            vertices[32+i] = center + SIMD3(0.07 * cos(phase), 0.06 * sin(phase), -0.007)
            let a = ring[i], b = ring[(i+1) % 16], c = UInt16(32+i), d = UInt16(32+(i+1) % 16)
            indices += [a,c,d,a,d,b]
        }
        var values = [String: Float]()
        var pose = matrix_identity_float4x4
        if eye {
            pose = simd_float4x4(simd_quatf(angle: 0.55, axis: [0,1,0]))
            if fill {
                var left = matrix_identity_float4x4
                left.columns.3 = SIMD4(center - SIMD3(0,0,0.012), 1)
                EyePose.encode(left: left, right: matrix_identity_float4x4, into: &values)
            }
        } else if fill {
            values = ["internalTongueVisible": 1, "internalTongueX": 0.5, "internalTongueY": 0.5,
                      "internalTongueWidth": 0.65, "internalTongueHeight": 0.78]
        }
        return FaceFrame(timestamp: 1, isTracked: true, pose: pose, shapes: values,
                         vertices: vertices, indices: indices)
    }

    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    func tonguePixelsMoveMirrorAndRespectDepth() throws {
        let gpu = try #require(try MeshGPU())
        let device = gpu.queue.device
        func texture(_ format: MTLPixelFormat, _ storage: MTLStorageMode) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: size,
                                                             height: size, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = storage
            return try #require(device.makeTexture(descriptor: d))
        }
        let color = try texture(.bgra8Unorm, .shared)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.depthAttachment.texture = try texture(.depth32Float, .private)
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        var mesh = Mesh()
        func raster(_ frame: FaceFrame, mirrored: Bool = false, close: Bool = true) throws -> [UInt8] {
            let command = try #require(gpu.queue.makeCommandBuffer())
            let encoder = try #require(command.makeRenderCommandEncoder(descriptor: pass))
            mesh.draw(frame: frame, mirrored: mirrored, mouthOnly: close, reference: frame.vertices,
                      gpu: gpu, size: CGSize(width: size, height: size), encoder: encoder)
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            var bytes = [UInt8](repeating: 0, count: size * size * 4)
            color.getBytes(&bytes, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            return bytes
        }
        func pixels(_ frame: FaceFrame, mirrored: Bool = false, close: Bool = true) throws -> [SIMD2<Int>] {
            let bytes = try raster(frame, mirrored: mirrored, close: close)
            return (0..<(size * size)).compactMap { i in
                Int(bytes[4*i+2]) > Int(bytes[4*i+1]) + 30 ? SIMD2(i % size, i / size) : nil
            }
        }
        let left = try pixels(face(x: 0.35, y: 0.33))
        let right = try pixels(face(x: 0.65, y: 0.67))
        let mirror = try pixels(face(x: 0.35, y: 0.33), mirrored: true)
        func mean(_ points: [SIMD2<Int>]) -> SIMD2<Int> {
            points.reduce(.zero, &+) / max(1, points.count)
        }
        try #require(left.count > 600 && right.count > 600)
        #expect(mean(right).x > mean(left).x + 25)
        #expect(mean(right).y < mean(left).y - 8)
        #expect(abs(mean(left).x + mean(mirror).x - size) <= 3)
        // Only one measured contour sample changed. The same bounding box
        // must produce a visibly different surface after a phone round trip.
        let packet = FaceWire.encode(face(notch: 0.22), includeTopology: true)
        var topology = [UInt16]()
        let clipped = try FaceWire.decode(packet.dropFirst(FaceWire.headerSize), topology: &topology)
        let full = try pixels(face()), notched = try pixels(clipped)
        #expect(full.count - notched.count > 45)
        let half = try pixels(face(edge: 0))
        #expect(half.count > 200 && half.allSatisfy { $0.x < size / 2 })
        #expect(try pixels(face(edge: -0.018)).isEmpty)
        #expect(try pixels(face(extended: true, occluded: true)).isEmpty)
        #expect(try pixels(face(gap: 0.001, extended: true)).isEmpty)
        #expect(try pixels(face(), close: false).count > 100)
        let tip = try pixels(face(gap: 0.030, extended: true))
        let lastY = try #require(tip.map(\.y).max())
        #expect(lastY > size * 4 / 5 && lastY < size - 8)
        #expect(try pixels(face(gap: 0.001)).isEmpty)

        // A weak seven-column segmentation in a wide opening once rendered
        // as three isolated spikes. Inspect actual tongue pixels at the lip.
        let large = face(gap: 0.034, extended: true)
        var noisy = large.shapes
        noisy["internalTongueWidth"] = 0.68
        let high: [Float] = [0.80,0.30,0.45,0.95,0.41,0.35,0.80]
        for i in high.indices {
            noisy[TongueMesh.topKey(i)] = high[i]
            noisy[TongueMesh.bottomKey(i)] = 0.20
        }
        let crown = try pixels(FaceFrame(timestamp: 1, isTracked: true, pose: large.pose, shapes: noisy,
                                         vertices: large.vertices, indices: large.indices))
        let highest = Dictionary(grouping: crown, by: \.x).compactMap { x, column in
            abs(x - size / 2) <= 30 ? column.map(\.y).min() : nil
        }
        try #require(highest.count == 61)
        #expect(highest.max()! - highest.min()! < 10)

        let opened = aperture(gap: 0.014, fill: false)
        let cavity = MouthCavity(frame: opened)
        try #require(cavity.rim.count == 16 && cavity.rim.contains(24) && cavity.rim.contains(25))
        let rim = cavity.vertices(for: opened).suffix(cavity.rim.count)
        #expect(rim.elementsEqual(cavity.rim.map { opened.vertices[$0] }))
        let dark = try raster(opened)
        let center = (size / 2 + (size / 2 + 26) * size) * 4
        #expect(dark[center + 3] == 255)
        #expect(dark[center + 2] > dark[center + 1] && dark[center + 2] < 44)
        #expect(try pixels(opened).isEmpty)
        #expect(try pixels(aperture(gap: 0.014)).count > 2400)

        // Eye geometry must contribute visible pixels while open and vanish
        // at closure, even at an oblique angle with a slanted lid.
        for gap: Float in [0.009, 0] {
            let hollow = try raster(aperture(gap: gap, eye: true, fill: false), close: false)
            let filled = try raster(aperture(gap: gap, eye: true), close: false)
            let changes = zip(hollow, filled).filter { $0 != $1 }.count
            if gap == 0 { #expect(changes == 0) }
            else { #expect(changes > 700) }
        }
    }
}
