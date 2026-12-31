import MetalKit
import SwiftUI

struct FaceMeshView: View {
    let frame: FaceFrame
    let mirrored: Bool
    var mouthOnly = false
    var reference: [SIMD3<Float>]?

    var body: some View {
        if let gpu = MeshGPU.shared {
            MeshCanvas(frame: frame, mirrored: mirrored, mouthOnly: mouthOnly, reference: reference, gpu: gpu)
                .accessibilityLabel(mouthOnly ? "3D mouth mesh" : "3D face mesh")
        } else {
            ContentUnavailableView("Mesh unavailable", systemImage: "cube.transparent",
                                   description: Text("This view requires Metal."))
        }
    }
}

#if os(macOS)
private typealias NativeView = NSViewRepresentable
#else
private typealias NativeView = UIViewRepresentable
#endif

private struct MeshCanvas: NativeView {
    let frame: FaceFrame
    let mirrored: Bool
    let mouthOnly: Bool
    let reference: [SIMD3<Float>]?
    let gpu: MeshGPU

    #if os(macOS)
    func makeNSView(context: Context) -> Surface { makeSurface() }
    func updateNSView(_ view: Surface, context: Context) {
        view.input = self
        view.needsDisplay = true
    }
    #else
    func makeUIView(context: Context) -> Surface { makeSurface() }
    func updateUIView(_ view: Surface, context: Context) {
        view.input = self
        view.setNeedsDisplay()
    }
    #endif

    private func makeSurface() -> Surface {
        let view = Surface(frame: .zero, device: gpu.queue.device)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        #if os(macOS)
        view.layer?.isOpaque = false
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        #endif
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.depthStencilPixelFormat = .depth32Float
        return view
    }

    final class Surface: MTKView {
        #if os(macOS)
        override var isOpaque: Bool { false }
        #endif
        var input: MeshCanvas?
        private var mesh = Mesh()

        override func draw(_ dirtyRect: CGRect) {
            guard let input, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
                  let command = input.gpu.queue.makeCommandBuffer(),
                  let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
            mesh.draw(frame: input.frame, mirrored: input.mirrored, mouthOnly: input.mouthOnly,
                      reference: input.reference, gpu: input.gpu, size: drawableSize, encoder: encoder)
            encoder.endEncoding()
            command.present(drawable)
            command.commit()
        }
    }
}

/// Reserve room below the resting chin. The bounding sphere contains the
/// initial silhouette at every orientation. A larger later expression can
/// expand this envelope once, but closing the jaw never zooms the face back in.
struct FaceFraming {
    private(set) var center = SIMD3<Float>.zero
    private(set) var radius: Float = 0
    private(set) var closeUpRadius: Float = 0
    private(set) var closeUpY: Float = 0

    init() {}

    init(vertices: [SIMD3<Float>], jawOpen: Float) {
        guard let first = vertices.first else { return }
        let low = vertices.reduce(first, simd_min)
        let high = vertices.reduce(first, simd_max)
        let span = max(0.001, simd_reduce_max(high - low))
        let extra = min(0.026, span * 0.135) * (1 - min(1, max(0, jawOpen)))
        center = (high + low) * 0.5
        center.y -= extra * 0.5
        radius = (span + extra) * 0.59
        for point in vertices { include(distance(point, center)) }
        let known = vertices.count == TongueMesh.faceCount
        closeUpRadius = span * (known ? 0.31 : 0.38)
        closeUpY = known ? (vertices[24].y + vertices[25].y) * 0.5 + 0.006 : center.y - 0.15 * span
    }

    mutating func include(_ extent: Float) {
        if extent > radius * 0.92 { radius = extent * 1.11 }
    }

    mutating func includeInCloseUp(_ extent: Float) {
        if extent > closeUpRadius * 0.92 { closeUpRadius = extent * 1.11 }
    }
}

/// Depth updates arrive less often than mesh frames. Filter the lighting
/// inputs in face coordinates, leaving geometry and head motion immediate.
struct SkinLighting {
    private var history: [SIMD4<Float>] = []
    private var lastTime = -Double.infinity
    private var slow: Float = 1
    private var fast: Float = 1

    mutating func begin(count: Int, time: Double) {
        let dt = Float(time - lastTime)
        lastTime = time
        if history.count != count || !(0...0.2).contains(dt) {
            history = .init(repeating: .zero, count: count)
        }
        slow = 1 - exp(-max(0, dt) / 0.085)
        fast = 1 - exp(-max(0, dt) / 0.014)
    }

    mutating func shade(_ i: Int, normal: SIMD3<Float>, curvature: Float) -> SIMD4<Float> {
        let previous = history[i]
        let old = SIMD3(previous.x, previous.y, previous.z)
        // A collapsing triangle has no reliable direction.
        guard length_squared(normal) > 1e-24 else { return previous }
        let n = normalize(normal)
        let change = simd_smoothstep(0.006, 0.10, 1 - dot(old, n))
        let alpha = old == .zero ? 1 : slow + (fast - slow) * change
        let direction = old + (n - old) * alpha
        let stable = length_squared(direction) > 1e-6 ? normalize(direction) : n
        let fold = previous.w + (curvature - previous.w) * alpha
        history[i] = SIMD4(stable, fold)
        return history[i]
    }
}

struct Mesh {
    struct Vertex {
        var point: SIMD4<Float>
        var normal: SIMD3<Float> = .zero
        var material: Float = 0
        var crease: Float = 0
        var eyeUV: SIMD2<Float> = .zero
    }

    private var triangles: [UInt16] = []
    private var vertexCounts = SIMD4<Int>.zero
    private var eyes = EyeMesh()
    private var cavity = MouthCavity()
    private var eyeMask = 0
    private var generation: Float?
    private var indexBuffer: MTLBuffer?
    private var largestIndex = 0
    private var framing = FaceFraming()
    private var lighting = SkinLighting()

    @MainActor
    mutating func draw(frame: FaceFrame, mirrored: Bool, mouthOnly: Bool, reference: [SIMD3<Float>]?,
                       gpu: MeshGPU, size: CGSize, encoder: MTLRenderCommandEncoder) {
        guard frame.isTracked, !frame.vertices.isEmpty, !frame.indices.isEmpty,
              size.width > 0, size.height > 0 else { return }

        // ARKit's topology is fixed. Frame the first face once so opening the jaw
        // doesn't zoom the whole head or move the forehead up and down.
        let tongue = TongueMesh.points(for: frame)
        if triangles != frame.indices || frame.vertices.count != vertexCounts.x ||
            generation != frame["fitGeneration"] {
            generation = frame["fitGeneration"]
            lighting = SkinLighting()
            eyeMask = -1
            guard frame.indices.count.isMultiple(of: 3), let last = frame.indices.max() else { return }
            triangles = frame.indices
            largestIndex = Int(last)
            indexBuffer = nil
            cavity = MouthCavity(frame: frame)
            framing = FaceFraming(vertices: frame.vertices, jawOpen: frame["jawOpen"])
        }
        let available = (EyePose(frame, left: true) == nil ? 0 : 1)
            | (EyePose(frame, left: false) == nil ? 0 : 2)
        if eyeMask != available {
            eyeMask = available
            eyes = available == 0 ? EyeMesh() : EyeMesh(frame: frame)
            indexBuffer = nil
        }
        let eyeVertices = eyes.vertices(for: frame)
        let backing = cavity.vertices(for: frame)
        let counts = SIMD4(frame.vertices.count, tongue.count, eyeVertices.count, backing.count)
        let count = frame.vertices.count + tongue.count + eyeVertices.count + backing.count
        guard count <= Int(UInt16.max) else { return }
        // Changing the optional geometry must never reset the camera.
        if counts != vertexCounts || indexBuffer == nil {
            vertexCounts = counts
            var indices = triangles
            if !tongue.isEmpty {
                indices += TongueMesh.triangles.map { $0 + UInt16(frame.vertices.count) }
            }
            if !eyeVertices.isEmpty {
                indices += eyes.triangles.map { $0 + UInt16(frame.vertices.count + tongue.count) }
            }
            if !backing.isEmpty {
                indices += cavity.triangles.map { $0 + UInt16(count - backing.count) }
            }
            indexBuffer = gpu.queue.device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride,
                                                       options: .storageModeShared)
        }

        // A fresh, small shared buffer keeps the previous frame immutable until
        // the GPU finishes. Produce area-weighted smooth normals in the same pass.
        guard largestIndex < frame.vertices.count, let indexBuffer, let buffer = gpu.queue.device.makeBuffer(
            length: count * MemoryLayout<Vertex>.stride, options: .storageModeShared
        ) else { return }
        let vertices = buffer.contents().bindMemory(to: Vertex.self, capacity: count)
        var depthRange = framing.radius
        var faceExtent: Float = 0
        // Fix the close-up to the initial framing. Following the moving lips
        // every frame would cancel part of the motion we want to see.
        var origin = framing.center
        if mouthOnly { origin.y = framing.closeUpY }
        let reference = reference?.count == frame.vertices.count ? reference : nil
        for i in 0..<count {
            let tongueIndex = i - frame.vertices.count
            let eyeIndex = tongueIndex - tongue.count
            let backingIndex = eyeIndex - eyeVertices.count
            let point = backingIndex >= 0 ? backing[backingIndex] : eyeIndex >= 0 ? eyeVertices[eyeIndex].point :
                (tongueIndex < 0 ? frame.vertices[i] : tongue[tongueIndex])
            let local = SIMD4(point - origin, 0)
            let p = mouthOnly ? local : frame.pose * local
            let position = SIMD3(mirrored ? -p.x : p.x, p.y, p.z)
            depthRange = max(depthRange, abs(position.z) * 1.03)
            if backingIndex < 0 { faceExtent = max(faceExtent, abs(position.x), abs(position.y)) }
            // Measure in face-local space before head pose, cropping or mirroring.
            var motion: Float = 0
            if let reference, i < reference.count { motion = simd_distance(point, reference[i]) }
            vertices[i] = Vertex(point: SIMD4(position, motion))
            if backingIndex >= 0 {
                vertices[i].material = 3 + cavity.radius(at: backingIndex)
            } else if eyeIndex >= 0 {
                vertices[i].material = 2
                vertices[i].eyeUV = eyeVertices[eyeIndex].uv
            } else if tongueIndex >= 0 {
                vertices[i].material = 1 + 0.8 * TongueMesh.progress(at: tongueIndex)
                if mouthOnly { framing.includeInCloseUp(max(abs(p.x), abs(p.y))) }
            }
        }
        let indexCount = indexBuffer.length / MemoryLayout<UInt16>.stride
        let indices = indexBuffer.contents().assumingMemoryBound(to: UInt16.self)
        // Occlusion proxy from one-ring concavity. Accumulate in the normal
        // pass so folds at the nose, eyes and lips follow this exact mesh.
        var edges = [SIMD4<Float>](repeating: .zero, count: frame.vertices.count)
        var facing: Float = 0
        for i in stride(from: 0, to: indexCount, by: 3) {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            let normal: SIMD3<Float>
            if i < triangles.count {
                let u = frame.vertices[b] - frame.vertices[a]
                let v = frame.vertices[c] - frame.vertices[a]
                normal = cross(u, v)
                let lu = length(u), lv = length(v), lw = length(u - v)
                edges[a] += SIMD4(u + v, lu + lv)
                edges[b] += SIMD4(v - 2 * u, lu + lw)
                edges[c] += SIMD4(u - 2 * v, lv + lw)
                facing += normal.z
            } else {
                let u = vertices[b].point - vertices[a].point
                let v = vertices[c].point - vertices[a].point
                normal = cross(SIMD3(u.x, u.y, u.z), SIMD3(v.x, v.y, v.z))
            }
            vertices[a].normal += normal
            vertices[b].normal += normal
            vertices[c].normal += normal
        }
        lighting.begin(count: edges.count, time: frame.timestamp)
        let winding: Float = facing < 0 ? -1 : 1
        for i in edges.indices {
            let e = edges[i], n = vertices[i].normal
            let scale = e.w * length(n)
            let curvature = scale > 1e-14 ? winding * dot(n, SIMD3(e.x, e.y, e.z)) / scale : 0
            let shaded = lighting.shade(i, normal: n, curvature: curvature)
            let local = SIMD4(shaded.x, shaded.y, shaded.z, 0)
            let view = mouthOnly ? local : frame.pose * local
            vertices[i].normal = SIMD3(mirrored ? -view.x : view.x, view.y, view.z)
            vertices[i].crease = simd_smoothstep(0.045, 0.32, shaded.w)
        }

        if !mouthOnly { framing.include(faceExtent) }
        let radius = mouthOnly ? framing.closeUpRadius : framing.radius
        let scale = Float(min(size.width, size.height)) / radius
        let interior = !tongue.isEmpty && TongueMesh.mode(for: frame) == .interior
        var projection = SIMD4(scale / Float(size.width), scale / Float(size.height), -0.48 / depthRange, interior ? 1 : 0)
        encoder.setRenderPipelineState(gpu.pipeline)
        encoder.setDepthStencilState(gpu.depth)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBuffer(indexBuffer, offset: 0, index: 1)
        encoder.setVertexBytes(&projection, length: MemoryLayout.size(ofValue: projection), index: 2)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: indexCount)
    }
}

@MainActor
struct MeshGPU {
    static let shared = try? MeshGPU()
    let queue: MTLCommandQueue
    let pipeline: MTLRenderPipelineState
    let depth: MTLDepthStencilState

    init?() throws {
        let depthSettings = MTLDepthStencilDescriptor()
        depthSettings.depthCompareFunction = .less
        depthSettings.isDepthWriteEnabled = true
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let depth = device.makeDepthStencilState(descriptor: depthSettings) else { return nil }
        self.queue = queue
        self.depth = depth
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let settings = MTLRenderPipelineDescriptor()
        settings.vertexFunction = library.makeFunction(name: "projectFace")
        settings.fragmentFunction = library.makeFunction(name: "shadeFace")
        settings.colorAttachments[0].pixelFormat = .bgra8Unorm
        settings.depthAttachmentPixelFormat = .depth32Float
        pipeline = try device.makeRenderPipelineState(descriptor: settings)
    }

    // Barycentric distances give antialiased triangle edges in the same pass
    // as the shaded surface, with no back edges bleeding through the face.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 point; float3 normal; float material, crease; float2 eyeUV; };
    struct Surface { float4 position [[position]]; float3 normal, bary; float motion, material, crease; float2 eyeUV; };

    vertex Surface projectFace(uint id [[vertex_id]],
                               const device Vertex *vertices [[buffer(0)]],
                               const device ushort *indices [[buffer(1)]],
                               constant float4 &scale [[buffer(2)]]) {
        Vertex v = vertices[indices[id]];
        float3 p = v.point.xyz * scale.xyz;
        // Face occupies [.02, .98]. Keep eyes and interior tongue behind
        // tracked skin even when lids pinch shut or lip corners recede.
        // The recessed backing stays behind every visible tongue triangle.
        if (v.material > 2.5) {
            p.z = 0.498 + 0.003 * p.z;
        } else if (v.material >= 1.9 || (scale.w > 0.5 && v.material > 0.5)) {
            p.z = 0.49 + 0.01 * p.z;
        }
        float3 bary = 0;
        bary[id % 3] = 1;
        float3 n = length(v.normal) > 1e-12 ? normalize(v.normal) : float3(0, 0, 1);
        return {float4(p.xy, p.z + 0.5, 1), n, bary, v.point.w, v.material, v.crease, v.eyeUV};
    }

    fragment float4 shadeFace(Surface s [[stage_in]]) {
        if (s.material > 2.5) {
            float edge = smoothstep(3.28, 4.0, s.material);
            return float4(mix(float3(0.048, 0.029, 0.042), float3(0.158, 0.082, 0.102), edge), 1);
        }
        float3 n = s.normal * rsqrt(max(dot(s.normal, s.normal), 1e-6));
        // A hard normal flip at grazing angles flashes around eyelids
        // and nostrils. Feather the two sides into a broad fill light.
        n.xy *= 2 * smoothstep(-0.38, 0.38, n.z) - 1;
        n.z = saturate(abs(n.z));
        float3 key = normalize(float3(0, 0.66, 0.90));
        float light = saturate(0.39 + 0.58 * dot(n, key));
        float rim = pow(1 - n.z, 2.0);
        float gloss = pow(saturate(dot(n, normalize(key + float3(0, 0, 1)))), 8.0);
        float3 base = mix(float3(0.075, 0.24, 0.25), float3(0.64, 0.91, 0.82), light);
        base += float3(0.18, 0.32, 0.29) * rim + float3(0.07, 0.06, 0.06) * gloss;

        float3 distance = s.bary / max(fwidth(s.bary), 1e-6);
        float line = 1 - smoothstep(0.10, 1.22, min3(distance.x, distance.y, distance.z));
        float3 ink = mix(float3(0.58, 0.99, 0.88), float3(0.05, 0.26, 0.23), light);
        base *= 1 - 0.26 * s.crease;
        ink *= 1 - 0.26 * s.crease;
        float mm = s.motion * 1000;
        float3 heat = mix(float3(1.0, 0.88, 0.21), float3(1.0, 0.39, 0.03), smoothstep(1.8, 4.0, mm));
        base = mix(base, heat * (0.62 + 0.44 * light), smoothstep(0.25, 2.0, mm));
        if (s.material > 0.5 && s.material < 1.9) {
            // Light falls off toward the back of the mouth. Keep the narrow
            // facets legible without the wire pattern overwhelming the tip.
            float front = smoothstep(1.0, 1.72, s.material);
            float wet = pow(saturate(dot(n, normalize(float3(0.0, 0.40, 1.0)))), 48.0);
            base = mix(float3(0.43, 0.075, 0.125), float3(0.97, 0.51, 0.49), light);
            base += float3(0.10, 0.08, 0.08) * gloss + 0.14 * wet;
            base *= 0.45 + 0.55 * front;
            ink = mix(float3(0.96, 0.45, 0.45), float3(0.32, 0.04, 0.11), light);
            line *= 0.68;
        }
        if (s.material >= 1.9) {
            float r = length(s.eyeUV) * 1000;
            float edge = clamp(fwidth(r), 0.10, 1.0);
            float iris = 1 - smoothstep(5.3 - edge, 5.3 + edge, r);
            float pupil = 1 - smoothstep(2.1 - edge, 2.1 + edge, r);
            float3 sclera = float3(0.50, 0.75, 0.71) * (0.63 + 0.37 * light);
            float3 ring = float3(0.055, 0.31, 0.30) * (1.05 - 0.68 * smoothstep(3.9, 5.3, r));
            base = mix(mix(sclera, ring, iris), float3(0.018, 0.053, 0.062), pupil);
            float2 reflection = (s.eyeUV * 1000 - float2(0, 2.2)) / float2(1.25, 0.65);
            base += 0.25 * exp(-dot(reflection, reflection));
            ink = float3(0.24, 0.54, 0.53);
            line *= 0.36;
        }
        return float4(mix(base, ink, 0.31 * line), 1);
    }
    """
}
