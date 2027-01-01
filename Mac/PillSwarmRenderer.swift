import Metal

/// Mac presentation of the 39 × 81 particles in Phone/SignalSwarm.swift.
/// Keep the phone's palette and delayed lip response. Project the field
/// into the shallow pill while keeping the small particle cores round.
@MainActor
final class PillSwarmRenderer {
    static let shared = MTLCreateSystemDefaultDevice().flatMap { try? PillSwarmRenderer(device: $0) }
    var device: MTLDevice { queue.device }
    private enum RenderError: Error { case commandQueueUnavailable }
    private let queue: MTLCommandQueue
    private let particles: MTLRenderPipelineState
    private let filter: MTLRenderPipelineState
    private let field: MTLTexture
    // Ripple strength, image sharing, lip opening, lateral displacement.
    private var current = SIMD4<Float>.zero
    private var time: Float = 0
    // Only scalar motion levels cross the renderer boundary. Different
    // parts of the wave follow a gesture up to 0.6 seconds later.
    private var history = [Float](repeating: 0, count: 20)
    private var fractionalFrame: Float = 0

    init(device: MTLDevice) throws {
        guard let queue = device.makeCommandQueue() else { throw RenderError.commandQueueUnavailable }
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        func pipeline(_ name: String, _ format: MTLPixelFormat, additive: Bool = false) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: name + "Vertex")
            descriptor.fragmentFunction = library.makeFunction(name: name + "Fragment")
            let color = descriptor.colorAttachments[0]!
            color.pixelFormat = format
            if additive {
                color.isBlendingEnabled = true
                color.destinationRGBBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
        particles = try pipeline("swarm", .rgba16Float, additive: true)
        filter = try pipeline("filter", .bgra8Unorm)
        // Mip level two averages a 4 × 4 footprint per Retina pixel.
        let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
            width: 4 * 188, height: 4 * 56, mipmapped: true)
        spec.storageMode = .private
        spec.usage = [.renderTarget, .shaderRead]
        guard let texture = device.makeTexture(descriptor: spec) else { throw RenderError.commandQueueUnavailable }
        field = texture
    }

    private func update(target: SIMD4<Float>, reduceMotion: Bool, elapsed: Float) -> SIMD4<Float> {
        if reduceMotion || elapsed > 0.25 {
            current = .zero
            fractionalFrame = 0
            for index in history.indices { history[index] = 0 }
        }
        if reduceMotion {
            // Negative input controls brightness only. Freeze all positions.
            return SIMD4(time, -max(target.x, target.z * 0.65), 0, 1)
        }
        let dt = min(0.08, max(0, elapsed))
        let before = current.x
        let follow = 1 - exp(-dt / 0.075)
        current += (target - current) * SIMD4(1 - exp(-dt / 0.05), 1 - exp(-dt / 0.14), follow, follow)
        time += dt * (0.53 + 0.92 * current.x)

        // Resample on a 30 Hz grid even if a render frame is late.
        fractionalFrame += dt * 30
        while fractionalFrame >= 1 {
            fractionalFrame -= 1
            history.removeLast()
            history.insert(current.x + (before - current.x) * fractionalFrame / (dt * 30), at: 0)
        }
        return SIMD4(time, current.x, current.y, 1)
    }

    func frame(pass: MTLRenderPassDescriptor, target: SIMD4<Float>, vertical: Bool, lightBackground: Bool,
               reduceMotion: Bool, elapsed: Float, lost: Float = 0) -> MTLCommandBuffer? {
        guard let command = queue.makeCommandBuffer() else { return nil }
        var values = update(target: target, reduceMotion: reduceMotion, elapsed: elapsed)
        values.w = lightBackground ? 1 : 0
        let size = MemoryLayout.size(ofValue: values)
        let deposit = MTLRenderPassDescriptor()
        deposit.colorAttachments[0].texture = field
        deposit.colorAttachments[0].loadAction = .clear
        deposit.colorAttachments[0].storeAction = .store
        guard let draw = command.makeRenderCommandEncoder(descriptor: deposit) else { return nil }
        draw.setRenderPipelineState(particles)
        draw.setVertexBytes(&values, length: size, index: 0)
        draw.setVertexBytes(history, length: history.count * MemoryLayout<Float>.stride, index: 1)
        var pose = SIMD4(current.z, current.w, min(1, max(0, lost)), 0)
        draw.setVertexBytes(&pose, length: MemoryLayout.size(ofValue: pose), index: 2)
        draw.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 39 * 81)
        draw.endEncoding()

        guard let blit = command.makeBlitCommandEncoder() else { return nil }
        blit.generateMipmaps(for: field)
        blit.endEncoding()
        // Only the particle pass uses time. The filter uses that slot for orientation.
        values.x = vertical ? 1 : 0
        guard let compose = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        compose.setRenderPipelineState(filter)
        compose.setFragmentTexture(field, index: 0)
        compose.setFragmentBytes(&values, length: size, index: 0)
        compose.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        compose.endEncoding()
        return command
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    constant float2 extent = float2(1.72,1.10);
    constant float aspect = (188. / 56.) * (extent.y / extent.x);
    float bell(float x) { return exp(-x*x); }

    float lag(constant float *past, float seconds) {
        float f = clamp(seconds*30., 0., 18.);
        int i = int(f);
        return mix(past[i],past[i+1],fract(f));
    }

    struct Particle {
        float4 position [[position]];
        float2 offset;
        float3 color;
        float radius;
    };

    // Draw the 39 currents as instanced quads. The next stage only changes
    // how the resulting light is sampled, never where the points travel.
    vertex Particle swarmVertex(uint corner [[vertex_id]], uint index [[instance_id]],
                                constant float4 &state [[buffer(0)]], constant float *past [[buffer(1)]],
                                constant float4 &pose [[buffer(2)]]) {
        int row = int(index / 81) - 19;
        float t = state.x;
        float live = state.z;
        float phase = 1.68*t + 0.3*sin(0.9*t);
        float v = float(row)/19.;
        float spacing = 0.043 + 0.004*sin(v*3.1);
        float drift = 0.19*t*cos(2.45*v) + 0.074*sin(1.16*t+3.3*v) + 0.16*v;
        float id = float(index % 81) - 40. - round(drift/spacing);
        float x = (id - 0.5*float(row&1))*spacing + drift;
        float envelope = bell(0.91*x) * (1. - 0.71*smoothstep(1.04,1.66,abs(x)));
        float u = 0.5 + 0.5*v;
        float delay = 0.16*abs(x - 0.16 - 0.45*pose.y) + 0.19*u;
        float a = 0.28*max(0.,state.y) + 0.53*lag(past,delay) + 0.19*lag(past,delay+0.11);
        a = max(a, 0.3*pose.z);
        float crest = 4.1*x - phase + 2.7*v + 0.32*sin(2.1*x+4.*v-0.57*phase);
        float curl = 6.6*x + 0.79*phase - 3.8*v;
        float y = envelope*((0.185+0.18*a+0.025*live)*v
            + (0.068+0.345*a)*sin(crest) + (0.026+0.087*a)*cos(curl));
        // Fan the inner currents apart while the tapered ends stay together.
        // Leave headroom for the traveling wave during a fast opening.
        float center = bell(1.25*x);
        y += center * pose.x * (0.49-0.18*a) * sin(1.57*v);
        y += 0.034 * sin(5.4*x - 0.73*phase) * bell(0.74*x);
        float2 hash = fract(sin(float2(id*56.8+row*124.7,id*33.2+row*46.83))*1352.83);
        y += (0.005+0.055*v*v)*sin(t + 6.28*hash.x)*envelope;
        float weight = (1. - smoothstep(0.68,1.53,abs(x)))
            * (1. - 0.94*smoothstep(0.56,1.11,abs(v)));
        float gleam = 0.52 + 0.48*cos(3.2*x-1.87*v-0.95*phase);
        float depth = 0.5 + 0.5*cos(crest + 0.36*sin(curl));
        float focus = gleam*0.51 + depth*0.49;
        float tint = 0.5+0.5*sin(2.5*x+2.8*v+0.52*phase);
        // On white accumulate absorption instead of light, so bright
        // strands become saturated colors at exactly the same positions.
        bool onWhite = state.w > 0.;
        float3 violet = onWhite ? float3(0.54,0.21,0.98) : float3(0.58,0.43,1.);
        float3 ice = onWhite ? float3(0.015,0.48,0.99) : float3(0.18,0.69,1.);
        float3 peach = onWhite ? float3(1.,0.20,0.28) : float3(1.,0.38,0.31);
        float3 core = onWhite ? float3(0.18,0.15,0.72) : float3(0.89,0.985,1.);
        float3 light = mix(violet,ice,0.5+0.5*sin(1.7*x-2.7*v-0.83*phase));
        light = mix(light,peach,smoothstep(0.87,1.,tint));
        light = mix(light,core,0.92*smoothstep(0.54,1.,focus));
        // While the face is out of view the same strands turn red.
        if (pose.z > 0.) {
            float3 crimson = onWhite ? float3(0.80,0.04,0.16) : float3(1.,0.16,0.20);
            float3 ember = onWhite ? float3(0.95,0.20,0.08) : float3(1.,0.36,0.22);
            float3 warm = onWhite ? float3(0.66,0.02,0.10) : float3(1.,0.80,0.76);
            float3 alert = mix(crimson,ember,0.5+0.5*sin(1.7*x-2.7*v-0.83*phase));
            alert = mix(alert,warm,0.65*smoothstep(0.54,1.,focus));
            // Sweep across the field so the change travels like the wave.
            float sweep = saturate(pose.z*1.6 - 0.6*(0.5+0.5*clamp(x/1.4,-1.,1.)));
            light = mix(light,alert,smoothstep(0.,1.,sweep));
        }
        if (onWhite) light = 1. - light;
        float radius = (0.005+0.008*focus+0.0015*hash.y)*sqrt(weight);
        float intensity = (0.35+0.78*focus)*(0.65+0.43*hash.y)*sqrt(weight);
        intensity *= 1. + 0.32*pose.x*center;
        intensity *= 1. + 0.7*pose.z;
        // A brighter strand every three rows separates the currents at
        // pill scale. Static point weights avoid flicker between frames.
        intensity *= (0.65 + 0.55 * hash.y) * (row % 3 == 0 ? 1.52 : 0.32);
        float2 offset = float2(corner & 1 ? 0.5 : -0.5, corner & 2 ? 1. : -1.) * float2(spacing,0.065);
        float shift = pose.y * (0.13 + 0.25*center) * (1. - 0.38*v);
        // Give quiet gestures more space while retaining the tallest waves.
        y *= 1.95/(1.+0.93*abs(y));
        float2 position = (float2(x+shift,y) + offset)/extent;
        offset.y /= aspect;
        return {float4(position,0,1), offset, light*intensity, radius};
    }

    fragment half4 swarmFragment(Particle point [[stage_in]]) {
        float d = length(point.offset);
        float core = 1. - smoothstep(point.radius-0.0034,point.radius+0.0034,d);
        float scatter = 0.13*bell(d*66.);
        return half4(half3(point.color*(core+scatter)),0);
    }

    struct Vertex { float4 position [[position]]; float2 uv; };

    vertex Vertex filterVertex(uint i [[vertex_id]]) {
        float2 p = float2(i == 1 ? 3. : -1., i == 2 ? 3. : -1.);
        return {float4(p,0,1),p*extent};
    }

    fragment float4 filterFragment(Vertex input [[stage_in]], constant float4 &state [[buffer(0)]],
                                   texture2d<float> field [[texture(0)]]) {
        constexpr sampler linearSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float2 p = input.uv/extent;
        if (state.x > 0.) p = float2(-p.y,p.x);
        float2 uv = 0.5 + p*float2(0.5,-0.5);
        float3 density = field.sample(linearSampler,uv).rgb;
        float3 halo = field.sample(linearSampler,uv,bias(1.65)).rgb;
        float3 swarm = 1.-exp(-(density+0.3*halo)*(1.6+0.35*state.z+0.87*max(0.,-state.y)));
        // Finish the fade before the outermost samples, including at 1×.
        float mask = 1.-smoothstep(0.85,0.96,max(abs(p.x),abs(p.y)));
        float alpha = max(swarm.r, max(swarm.g,swarm.b));
        // Premultiplied RGB keeps empty pixels transparent in both themes.
        return float4(state.w > 0. ? alpha - swarm : swarm, alpha)*mask;
    }
    """
}
