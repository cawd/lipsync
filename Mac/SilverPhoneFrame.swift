import SwiftUI

/// The silver iPhone 17 Pro, with its side buttons.
struct SilverPhoneFrame<Content: View>: View {
    let phone: SilverPhone
    let palette: SetupPalette
    /// Scales the deep drop shadow.
    var shadow = 1.0
    @ViewBuilder let content: Content

    var body: some View {
        let w = phone.width, h = phone.height, px = phone.pixel
        let presence = Double(phone.presence)
        let body = PhoneOutline(phone: phone, inset: 0)
        let margin = SilverHousing.margin
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                // The deep shadow is meant for a dark page.
                body.fill(palette.dark ? Color(red: 0, green: 0, blue: 10 / 255, opacity: 0.9 * shadow)
                          : Color.black.opacity(0.3 * shadow))
                    .padding(20 * px)
                    .offset(y: 30 * px)
                    .blur(radius: 35 * px)
                SilverHousing(phone: phone, strong: palette.strong)
                    .equatable()
                    .frame(width: w + 2 * margin, height: h + 2 * margin)
                    .offset(x: -margin, y: -margin)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .opacity(min(1, presence * 2))
            ZStack(alignment: .topLeading) {
                Color.black
                content
                island
                    .frame(width: phone.island.width, height: phone.island.height)
                    .offset(x: phone.island.minX, y: phone.island.minY)
                    .opacity(presence)
            }
            .frame(width: phone.glass.width, height: phone.glass.height, alignment: .topLeading)
            .clipShape(PhoneOutline(phone: phone, inset: phone.inset))
            .padding(phone.inset)
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    private var island: some View {
        let side = phone.island.height, r = side * 0.27
        return Capsule().fill(.black)
            .overlay(alignment: .trailing) {
                if phone.detail > 0 {
                    Circle()
                        .fill(RadialGradient(gradient: SilverHousing.lens, center: UnitPoint(x: 0.45, y: 0.42),
                                             startRadius: 0, endRadius: r * 1.2))
                        .overlay {
                            Circle().fill(SilverHousing.hex(0x9aa8ff, 0.45))
                                .frame(width: r * 0.26, height: r * 0.26)
                                .offset(x: -r * 0.3, y: -r * 0.32)
                        }
                        .frame(width: r * 2, height: r * 2)
                        .padding(.trailing, side / 2 - r)
                        .opacity(Double(phone.detail))
                }
            }
    }
}

private struct PhoneOutline: Shape {
    let phone: SilverPhone
    let inset: CGFloat
    func path(in rect: CGRect) -> Path { Path(phone.outline(in: rect, inset: inset)) }
}

/// Buttons, rolled aluminum edge and cover glass.
private struct SilverHousing: View, Equatable {
    let phone: SilverPhone
    let strong: Bool

    /// Room around the body for buttons and the contrast outline.
    static let margin: CGFloat = 6

    static func hex(_ v: UInt32, _ a: Double = 1) -> Color {
        Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255, opacity: a)
    }
    private static func silver(_ v: Double) -> Color {
        Color(red: min(1, v * 0.996), green: min(1, v), blue: min(1, v * 1.012))
    }
    private static func gradient(_ stops: [(Color, CGFloat)]) -> Gradient {
        Gradient(stops: stops.map { .init(color: $0.0, location: $0.1) })
    }

    /// Cross-section of the rolled edge, outside in: depth in mm and brightness.
    private static let bands: [(depth: CGFloat, light: Gradient)] = {
        let section: [(CGFloat, Double)] = [(0, 0.46), (0.06, 0.56), (0.13, 0.66), (0.21, 0.75), (0.30, 0.83),
                                            (0.40, 0.90), (0.50, 0.96), (0.60, 0.99), (0.70, 0.95), (0.80, 0.89),
                                            (0.90, 0.82), (0.99, 0.75), (1.07, 0.68), (1.13, 0.52)]
        return section.map { d, v in
            (d / 1.2, gradient([(silver(v * 1.02), 0), (silver(v * 0.95), 0.2), (silver(v * 0.88), 0.55),
                                (silver(v * 0.80), 1)]))
        }
    }()
    private static let leftButton = gradient([(silver(0.45), 0), (silver(0.72), 0.2), (silver(0.90), 0.45), (silver(0.66), 0.7)])
    private static let rightButton = gradient([(silver(0.6), 0), (silver(0.62), 0.3), (silver(0.84), 0.55),
                                               (silver(0.66), 0.8), (silver(0.42), 1)])
    private static let buttonEnds = gradient([(.black.opacity(0.4), 0), (.black.opacity(0), 0.1), (.black.opacity(0), 0.9), (.black.opacity(0.45), 1)])
    private static let glassEdge = gradient([(hex(0x3a3b3f), 0), (hex(0x121214), 0.15), (hex(0x0e0e10), 0.8), (hex(0x26272a), 1)])
    static let lens = gradient([(hex(0x34427a), 0), (hex(0x171d3c), 0.2), (hex(0x0a0c15), 0.55), (hex(0x16171b), 1)])

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: Self.margin, y: Self.margin)
            draw(in: context)
        }
    }

    private func draw(in context: GraphicsContext) {
        let w = phone.width, h = phone.height, mm = phone.millimeter, rim = phone.rim
        let detail = Double(phone.detail)
        // One iOS point of the reference drawing.
        let pt = w / 433.88
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        func outline(_ d: CGFloat) -> Path { Path(phone.outline(in: bounds.insetBy(dx: d, dy: d), inset: d)) }
        func across(_ g: Gradient) -> GraphicsContext.Shading {
            .linearGradient(g, startPoint: .zero, endPoint: CGPoint(x: w, y: h))
        }
        func rounded(_ r: CGRect, _ radius: CGFloat) -> Path {
            Path(roundedRect: r, cornerRadius: min(radius, r.width / 2, r.height / 2), style: .circular)
        }
        // Buttons leave before the folding lower corner reaches them.
        let clear = phone.cornerExtent(inset: 0) * 0.6
        func shown(_ r: CGRect) -> Double {
            phone.presence >= 1 ? 1 : Double(min(1, max(0, (h - clear - r.maxY) / (phone.radius * 0.5))))
        }

        let edge = outline(0)
        let line = max(0.5, phone.pixel)
        if strong {
            context.stroke(edge, with: .color(.primary.opacity(0.7)), lineWidth: 1.5 * line)
        }

        for button in phone.buttons {
            let f = button.frame
            var c = context
            c.opacity = shown(f)
            let shape = rounded(f, min(phone.protrusion * 0.8, max(0.4, 2.4 * pt)))
            c.fill(shape, with: .linearGradient(button.left ? Self.leftButton : Self.rightButton,
                                                startPoint: CGPoint(x: f.minX, y: 0), endPoint: CGPoint(x: f.maxX, y: 0)))
            c.fill(shape, with: .linearGradient(Self.buttonEnds, startPoint: CGPoint(x: 0, y: f.minY),
                                                endPoint: CGPoint(x: 0, y: f.maxY)))
        }

        // A thin rim can't hold every band.
        let step = rim < 2.5 ? 3 : 1
        for i in stride(from: 0, to: Self.bands.count, by: step) {
            let band = Self.bands[i]
            context.fill(i == 0 ? edge : outline(band.depth * rim), with: across(band.light))
        }

        // Reflections where the edge turns through each corner.
        var shine = context
        shine.clip(to: outline(rim * 0.12))
        func spot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: Color, _ alpha: Double) {
            let center = CGPoint(x: x, y: y), r = radius * pt
            shine.fill(Path(CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                       with: .radialGradient(Gradient(colors: [color.opacity(alpha), color.opacity(0)]),
                                             center: center, startRadius: 0, endRadius: r))
        }
        let k = 3.2 * mm, far = 13 * mm, shade = Self.hex(0x34363a)
        spot(k, k, 34, .white, 0.85)
        spot(w - k, k, 30, .white, 0.6)
        spot(k, h - k, 30, .white, 0.55)
        spot(w - k, h - k, 30, .white, 0.4)
        spot(far, 0, 26, shade, 0.30)
        spot(0, far, 26, shade, 0.22)
        spot(w - far, 0, 26, shade, 0.30)
        spot(w, far, 26, shade, 0.30)
        spot(far, h, 26, shade, 0.25)
        spot(0, h - far, 26, shade, 0.25)
        spot(w - far, h, 26, shade, 0.25)
        spot(w, h - far, 26, shade, 0.25)

        if detail > 0 {
            // Antenna bands.
            for top in [16.6 * mm, h - 18.21 * mm] {
                for x in [0, w - rim] {
                    shine.fill(Path(CGRect(x: x, y: top, width: rim, height: 1.6 * mm)),
                               with: .color(Self.hex(0xe9e9e6, 0.35 * detail)))
                    for y in [top, top + 1.6 * mm] {
                        shine.fill(Path(CGRect(x: x, y: y - 0.25 * pt, width: rim, height: 0.5 * pt)),
                                   with: .color(Self.hex(0x4a4c50, 0.3 * detail)))
                    }
                }
            }
            let seam = phone.cameraControl
            context.fill(rounded(seam, 1.2 * pt), with: .color(Self.hex(0x55585e, 0.85 * detail * shown(seam))))
        }

        let glass = outline(rim)
        context.fill(glass, with: .color(Self.hex(0x060607)))
        if detail > 0 {
            var c = context
            c.opacity = detail
            let width = 0.2 * mm
            c.stroke(outline(rim + width / 2), with: across(Self.glassEdge), lineWidth: width)
            // The receiver slot between the housing and the glass.
            let slot = 27.38 * mm
            c.fill(rounded(CGRect(x: (w - slot) / 2, y: rim - 0.12 * mm, width: slot, height: width), 0.6 * pt),
                   with: .color(Self.hex(0x141416)))
        }
    }
}
