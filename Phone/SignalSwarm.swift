import MetalKit
import SwiftUI

/// One moving field of particles, seen either in color or through a digit filter.
struct SignalSwarm: UIViewRepresentable {
    let motion: LipMotion.Response
    let sharing: Bool
    let expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> Surface { Surface.make() }

    func updateUIView(_ view: Surface, context: Context) {
        view.show(motion, sharing: sharing, expanded: expanded, reduceMotion: reduceMotion)
    }

    /// Adjustments for the scripted interface. The defaults change nothing.
    struct Style: Equatable {
        var gain: Float = 1
        var speed: Float = 1
        /// Degrees.
        var hue: Float = 0
        var intensity: Float = 1
        /// Draws ink for a light background instead of light for a dark one.
        var onLight = false
    }

    final class Surface: MTKView {
        var target = SIMD4<Float>.zero
        var expanded = false
        var style = Style()

        static func make() -> Surface {
            let view = Surface(frame: .zero, device: MTLCreateSystemDefaultDevice())
            view.isOpaque = false
            view.backgroundColor = .clear
            view.preferredFramesPerSecond = 30
            return view
        }

        func show(_ motion: LipMotion.Response, sharing: Bool, expanded: Bool, reduceMotion: Bool) {
            target = expanded
                ? SIMD4(Float(motion.activity), sharing ? 1 : 0, motion.opening, motion.lateral)
                : .zero
            self.expanded = expanded
            if isPaused != reduceMotion { isPaused = reduceMotion }
            if enableSetNeedsDisplay != reduceMotion { enableSetNeedsDisplay = reduceMotion }
            if reduceMotion { setNeedsDisplay() }
        }
        private var lastDraw = CACurrentMediaTime()
        private lazy var renderer: SwarmRenderer? = {
            guard let device else { return nil }
            do {
                return try SwarmRenderer(device: device, format: colorPixelFormat)
            } catch {
                assertionFailure("Swarm renderer: \(error)")
                return nil
            }
        }()

        override func draw(_ rect: CGRect) {
            guard let renderer, let drawable = currentDrawable,
                  let pass = currentRenderPassDescriptor else { return }
            let now = CACurrentMediaTime()
            let elapsed = Float(now - lastDraw)
            lastDraw = now
            guard let command = renderer.frame(pass: pass, target: target, expanded: expanded,
                                               reduceMotion: isPaused, elapsed: elapsed, style: style) else { return }
            command.present(drawable)
            command.commit()
        }
    }
}

private final class SwarmRenderer {
    private enum RenderError: Error { case commandQueueUnavailable }
    private let queue: MTLCommandQueue
    private let particles: MTLRenderPipelineState
    private let filter: MTLRenderPipelineState
    private let format: MTLPixelFormat
    private var styled: MTLRenderPipelineState?
    private var ink: (particles: MTLRenderPipelineState, compose: MTLRenderPipelineState)?
    private var style = SignalSwarm.Style()
    private var field: MTLTexture?
    private var reveal: Float = 0
    // Ripple strength, image sharing, lip opening, lateral displacement.
    private var current = SIMD4<Float>.zero
    private var time: Float = 0
    // Only scalar motion levels cross the renderer boundary. Different
    // parts of the wave follow a gesture up to 0.6 seconds later.
    private var history = [Float](repeating: 0, count: 20)
    private var fractionalFrame: Float = 0

    init(device: MTLDevice, format: MTLPixelFormat) throws {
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
        filter = try pipeline("filter", format)
        self.format = format
    }

    private static func composable(_ shader: String) -> String {
        shader.replacingOccurrences(of: "fragment float4 filterFragment", with: "float4 composeLight")
            .replacingOccurrences(of: " [[stage_in]], constant float4 &state [[buffer(0)]],",
                                  with: ", constant float4 &state,")
            .replacingOccurrences(of: "texture2d<float> field [[texture(0)]]", with: "texture2d<float> field")
            + styledShader
    }

    private func composer(_ library: MTLLibrary) -> MTLRenderPipelineState? {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "filterVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "styledFragment")
        descriptor.colorAttachments[0].pixelFormat = format
        return try? queue.device.makeRenderPipelineState(descriptor: descriptor)
    }

    private func styledPipeline() -> MTLRenderPipelineState? {
        if let styled { return styled }
        // A separate library leaves the default shader exactly as it was.
        guard let library = try? queue.device.makeLibrary(source: Self.composable(Self.shader), options: nil)
        else { return nil }
        styled = composer(library)
        return styled
    }

    /// On white the field accumulates absorption, as the Mac's pill does, with
    /// lighter colors and less scatter. Both stages come from one library, which
    /// leaves the default shader exactly as it was.
    private func inkPipelines() -> (particles: MTLRenderPipelineState, compose: MTLRenderPipelineState)? {
        if let ink { return ink }
        let source = Self.shader
            .replacingOccurrences(of: "float3 violet = float3(0.58,0.43,1.);", with: "float3 violet = float3(0.50,0.36,1.);")
            .replacingOccurrences(of: "float3 ice = float3(0.18,0.69,1.);", with: "float3 ice = float3(0.12,0.56,1.);")
            .replacingOccurrences(of: "float3 peach = float3(1.,0.38,0.31);", with: "float3 peach = float3(1.,0.40,0.40);")
            .replacingOccurrences(of: "light = mix(light,float3(0.89,0.985,1.),0.92*smoothstep(0.54,1.,focus));",
                                  with: "light = 1. - mix(light,float3(0.36,0.40,0.95),0.6*smoothstep(0.54,1.,focus));")
            .replacingOccurrences(of: "float scatter = 0.17*bell(d*65.) + 0.043*bell(point.offset.y*31.);",
                                  with: "float scatter = 0.04*bell(d*65.);")
            .replacingOccurrences(of: "float radius = (0.004+0.009*focus+", with: "float radius = (0.0035+0.007*focus+")
            .replacingOccurrences(of: "float3 swarm = 1.-exp(-density*(1.6+0.35*state.z+0.87*max(0.,-state.y)));",
                                  with: "float3 swarm = inked(density*(1.+0.2*state.z+0.5*max(0.,-state.y)));")
            .replacingOccurrences(of: "float4 radiance(float3 rgb) {", with: Self.inkShader + "\n    float4 radiance(float3 rgb) {")
        guard let library = try? queue.device.makeLibrary(source: Self.composable(source), options: nil),
              let compose = composer(library) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "swarmVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "swarmFragment")
        let color = descriptor.colorAttachments[0]!
        color.pixelFormat = .rgba16Float
        color.isBlendingEnabled = true
        color.destinationRGBBlendFactor = .one
        guard let particles = try? queue.device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        ink = (particles, compose)
        return ink
    }

    private func update(target: SIMD4<Float>, expanded: Bool, reduceMotion: Bool, elapsed: Float) -> SIMD4<Float> {
        if reduceMotion || elapsed > 0.25 {
            current = .zero
            fractionalFrame = 0
            for index in history.indices { history[index] = 0 }
        }
        if reduceMotion {
            reveal = expanded ? 1 : 0
            // Negative input controls brightness only. Freeze all positions.
            return SIMD4(time, -max(target.x, target.z * 0.65), 0, reveal)
        }
        let dt = min(0.08, max(0, elapsed))
        reveal = min(1, max(0, reveal + (expanded ? dt / 1.26 : -dt / 1.04)))
        let before = current.x
        let follow = 1 - exp(-dt / 0.075)
        current += (target - current) * SIMD4(1 - exp(-dt / 0.05), 1 - exp(-dt / 0.14), follow, follow)
        time += dt * (0.53 + 0.92 * current.x) * style.speed

        // Resample on a 30 Hz grid even if a render frame is late.
        fractionalFrame += dt * 30
        while fractionalFrame >= 1 {
            fractionalFrame -= 1
            history.removeLast()
            history.insert(current.x + (before - current.x) * fractionalFrame / (dt * 30), at: 0)
        }
        return SIMD4(time, current.x, current.y, reveal)
    }

    func frame(pass: MTLRenderPassDescriptor, target: SIMD4<Float>, expanded: Bool,
               reduceMotion: Bool, elapsed: Float, style: SignalSwarm.Style = .init()) -> MTLCommandBuffer? {
        self.style = style
        var target = target
        if style.gain != 1 {
            target.x = min(1.5, target.x * style.gain)
            target.z = min(1.5, target.z * style.gain)
            target.w = min(1.5, max(-1.5, target.w * style.gain))
        }
        guard let output = pass.colorAttachments[0].texture else { return nil }
        if field?.width != output.width || field?.height != output.height {
            let spec = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                width: output.width, height: output.height, mipmapped: true)
            spec.storageMode = .private
            spec.usage = [.renderTarget, .shaderRead]
            field = queue.device.makeTexture(descriptor: spec)
        }
        guard let field, let command = queue.makeCommandBuffer() else { return nil }
        var values = update(target: target, expanded: expanded, reduceMotion: reduceMotion, elapsed: elapsed)
        let size = MemoryLayout.size(ofValue: values)
        let deposit = MTLRenderPassDescriptor()
        deposit.colorAttachments[0].texture = field
        deposit.colorAttachments[0].loadAction = .clear
        deposit.colorAttachments[0].storeAction = .store
        guard let draw = command.makeRenderCommandEncoder(descriptor: deposit) else { return nil }
        let ink = style.onLight ? inkPipelines() : nil
        draw.setRenderPipelineState(ink?.particles ?? particles)
        draw.setVertexBytes(&values, length: size, index: 0)
        draw.setVertexBytes(history, length: history.count * MemoryLayout<Float>.stride, index: 1)
        var pose = SIMD2(current.z, current.w)
        draw.setVertexBytes(&pose, length: MemoryLayout.size(ofValue: pose), index: 2)
        draw.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 39 * 81)
        draw.endEncoding()

        // The smaller mip levels average the light beneath each glyph.
        // Skip them whenever the full-color swarm is unobstructed.
        if reveal < 1 {
            guard let blit = command.makeBlitCommandEncoder() else { return nil }
            blit.generateMipmaps(for: field)
            blit.endEncoding()
        }
        guard let compose = command.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        if let look = ink?.compose ?? (style.hue != 0 || style.intensity != 1 ? styledPipeline() : nil) {
            let angle = style.hue * .pi / 180
            var adjust = SIMD4<Float>(cos(angle), sin(angle), style.intensity, ink != nil ? 1 : 0)
            compose.setRenderPipelineState(look)
            compose.setFragmentBytes(&adjust, length: MemoryLayout.size(ofValue: adjust), index: 1)
        } else {
            compose.setRenderPipelineState(filter)
        }
        compose.setFragmentTexture(field, index: 0)
        compose.setFragmentBytes(&values, length: size, index: 0)
        compose.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        compose.endEncoding()
        return command
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    constant float2 extent = float2(2.59,1.295);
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
                                constant float2 &pose [[buffer(2)]]) {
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
        float3 violet = float3(0.58,0.43,1.);
        float3 ice = float3(0.18,0.69,1.);
        float3 peach = float3(1.,0.38,0.31);
        float3 light = mix(violet,ice,0.5+0.5*sin(1.7*x-2.7*v-0.83*phase));
        light = mix(light,peach,smoothstep(0.87,1.,tint));
        light = mix(light,float3(0.89,0.985,1.),0.92*smoothstep(0.54,1.,focus));
        float radius = (0.004+0.009*focus+0.0015*hash.y)*sqrt(weight);
        float intensity = (0.35+0.78*focus)*(0.65+0.43*hash.y)*sqrt(weight);
        intensity *= 1. + 0.32*pose.x*center;
        float2 offset = float2(corner & 1 ? 0.5 : -0.5, corner & 2 ? 1. : -1.) * float2(spacing,0.065);
        float shift = pose.y * (0.13 + 0.25*center) * (1. - 0.38*v);
        float2 position = (float2(x+shift,y) + offset)/extent;
        return {float4(position,0,1), offset, light*intensity, radius};
    }

    fragment half4 swarmFragment(Particle point [[stage_in]]) {
        float d = length(point.offset);
        float core = 1. - smoothstep(point.radius-0.0034,point.radius+0.0034,d);
        float scatter = 0.17*bell(d*65.) + 0.043*bell(point.offset.y*31.);
        return half4(half3(point.color*(core+scatter)),0);
    }

    struct Vertex { float4 position [[position]]; float2 uv; };

    vertex Vertex filterVertex(uint i [[vertex_id]]) {
        float2 p = float2(i == 1 ? 3. : -1., i == 2 ? 3. : -1.);
        return {float4(p,0,1),p*extent};
    }

    // Low frequency value noise keeps the flow smooth through random
    // changes of direction. The pixel samples stay fixed to avoid shimmer.
    float noise(float t) {
        float2 k = floor(t) + float2(0,1);
        float2 n = fract(sin(k*71.43 + 2.1)*2315.7);
        return mix(n.x,n.y,smoothstep(0.,1.,fract(t))) - 0.5;
    }

    // Glyphs cut into the actual illumination, like a monochrome halftone.
    // Each cell keeps the same character while the light behind it drifts.
    float digit(float2 grid, float choice, float aa, float fold) {
        float2 p = grid;
        p.y *= 1.28;
        float size = 1.-fold;
        float zero = abs(length(float2(p.x, max(0.,abs(p.y)-0.15*size))) - 0.24*size);
        float one = min(length(float2(p.x-0.04*size, max(0.,abs(p.y)-0.39*size))),
                        length(float2(max(0.,abs(p.x)-0.21*size), p.y+0.39*size)));
        float2 flag = p - float2(0.04,0.39)*size;
        float2 tip = float2(-0.21,-0.16);
        flag -= tip*clamp(dot(flag,tip)/dot(tip,tip),0.,size);
        one = min(one,length(flag));
        float eight = abs(length(float2(p.x,abs(p.y)-0.19*size))-0.20*size);
        float d = choice > 0.89 ? eight : (choice > 0.48 ? one : zero);
        float stroke = mix(0.074,0.136,fold);
        return 1. - smoothstep(stroke-aa,stroke+aa,d);
    }

    // Treat the black field as transparent light over the touch gradient.
    // Peak intensity is the smallest valid alpha for these premultiplied colors.
    float4 radiance(float3 rgb) {
        return float4(rgb, max(rgb.r,max(rgb.g,rgb.b)));
    }

    fragment float4 filterFragment(Vertex vertexIn [[stage_in]], constant float4 &state [[buffer(0)]],
                                   texture2d<float> field [[texture(0)]]) {
        constexpr sampler linearSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
        float2 p = vertexIn.uv;
        float px = dfdx(p.x);
        float2 texel = float2(0.5,-0.5)/extent;
        float3 density = field.sample(linearSampler,0.5+p*texel,level(0.)).rgb;
        float3 swarm = 1.-exp(-density*(1.6+0.35*state.z+0.87*max(0.,-state.y)));
        if (state.w == 1.) return radiance(swarm);

        // Keep the rows in motion under the filter. Their phase is independent
        // of pairing so reversing the transition never resets a character.
        float t = state.x;
        float beat = 3.2*t + 0.7*noise(1.3*t);
        // The outer rows float farther apart at rest. Pull them back to
        // their exact sampling positions as the points come into focus.
        float idle = 1.-smoothstep(0.,0.47,state.w);
        float breath = 0.5 + 0.5*sin(1.9*t+0.58*sin(0.86*t));
        float x = p.x/1.32;
        float sweep = sin(4.3*x-beat+0.4*sin(beat*0.68));
        float curl = cos(8.*x+beat*0.71);
        float offset = (1.-0.65*saturate(x*x))*(0.079*sweep+0.024*curl);
        offset *= 1.+0.36*idle;
        float2 spacing = float2(0.078,0.088) + idle*float2(0.005+0.003*breath,0.012+0.009*breath);
        float2 grid = (p-float2(0,offset))/spacing;
        float row = round(grid.y);
        float speed = 1.74*cos(0.61*row+0.38)+0.28;
        float travel = speed*beat + 0.48*sin(beat+1.5*row);
        grid.x -= travel;
        float2 cell = round(grid);
        float seed = fract(sin(dot(cell,float2(12.9898,78.233)))*43758.545);
        float2 center = (cell+float2(travel,0))*spacing + float2(0,offset);
        float2 samplePoint = center;
        float taper = 1.-saturate(x*x);
        samplePoint.x /= 1.+idle*(0.035+0.037*breath);
        float loft = idle*taper*(0.44+0.23*breath+0.12*cos(4.*x-beat));
        samplePoint.y = (center.y - idle*offset*0.64)/(1.+loft);
        float2 uv = 0.5+samplePoint*texel;
        float lod = log2(spacing.x/px);
        float3 local = field.sample(linearSampler,uv,level(lod-0.20)).rgb;
        float3 soft = field.sample(linearSampler,uv,level(lod+0.67)).rgb;
        float energy = dot(mix(local,soft,0.19),float3(0.24,0.67,0.09));
        // At either end the particles meet in a much thinner band than
        // a character. Compensate for the extra black in those samples.
        float tips = smoothstep(0.97,1.4,abs(center.x));
        float luma = smoothstep(0.016,0.25-0.16*tips,energy)*(1.-exp(-energy*(2.65+2.5*tips)));
        float outline = length(float2(x,(center.y-offset)/(0.19+0.34*taper)));
        // Loosen a few dim characters along the edges while preserving
        // the brighter contour. Their light still comes from the same field.
        float3 fringe = field.sample(linearSampler,uv,level(lod+1.63)).rgb;
        float halo = smoothstep(0.62,1.,fract(seed*13.9))*bell((outline-1.09)*3.6);
        luma *= 1.-0.68*idle*smoothstep(0.53,1.28,outline);
        luma = max(luma, idle*halo*saturate(2.8*fringe.g));
        float pulse = 0.5 + 0.5*sin(1.9*beat+6.28*seed);
        float2 jitter = (0.12-0.08*luma)*float2(cos(beat+seed*15.),sin(beat+seed*21.));

        // Each character closes around its own current of light. Brighter
        // folds come into focus first. Timing is continuous in both directions.
        float phase = 0.5+0.5*sin(5.4*center.x-4.*center.y+1.23*t+0.53*curl);
        float shift = 0.17*(phase-0.5)+0.14*(luma-0.5)+0.12*(seed-0.5);
        float progress = saturate((state.w-0.12)/0.88);
        float stage = progress + 4.*progress*(1.-progress)*shift;
        float fold = smoothstep(0.19,0.61,stage);
        float ink = digit(grid-cell+jitter,seed,0.58*px/spacing.x,fold);
        float value = ink*luma*(0.67+0.23*pulse+0.13*seed+0.11*cos(4.1*center.x-beat*1.45-center.y));
        float3 tint = local/max(0.01,max(local.x,max(local.y,local.z)));
        float hue = smoothstep(0.08,0.51,stage);
        float3 bead = value*mix(float3(1.),tint,hue)*(1.+0.33*hue+0.29*(1.-idle)*(1.-fold));

        // Scatter light around each bead as the finer particles come into focus.
        float spread = smoothstep(0.31,0.93,stage);
        float distance = length((grid-cell+jitter)*float2(1.,1.13));
        float glow = bell(distance/(0.15+0.22*spread));
        float release = smoothstep(0.42,0.82,stage);
        float3 cluster = bead*(1.-release);
        cluster += tint*luma*glow*fold*(1.-spread)*0.23;
        float emerge = smoothstep(0.23,0.91,stage+glow*0.19);
        float3 light = swarm*mix(emerge,smoothstep(0.19,0.97,progress),0.42);
        return radiance(light + (1.-light)*cluster);
    }
    """

    // Coverage levels off while the hue stays, so overlapping strands never darken.
    private static let inkShader = """
    float3 inked(float3 density) {
        float peak = max(density.r,max(density.g,density.b));
        float3 hue = density/max(peak,1e-4);
        return hue*(0.66*(1.-exp(-peak*2.6)));
    }
    """

    // Hue rotation about the gray axis, then brightness. Only used when
    // either differs from the default or the background is light.
    private static let styledShader = """

    fragment float4 styledFragment(Vertex vertexIn [[stage_in]], constant float4 &state [[buffer(0)]],
                                   constant float4 &look [[buffer(1)]], texture2d<float> field [[texture(0)]]) {
        float3 rgb = composeLight(vertexIn, state, field).rgb;
        float3 axis = float3(0.57735);
        rgb = rgb*look.x + cross(axis,rgb)*look.y + axis*dot(axis,rgb)*(1.-look.x);
        float4 light = radiance(saturate(max(rgb,0.)*look.z));
        return look.w > 0. ? float4(light.a - light.rgb, light.a) : light;
    }
    """
}
