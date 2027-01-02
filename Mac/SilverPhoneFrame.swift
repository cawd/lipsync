import SwiftUI

/// The website's silver iPhone 17 Pro, with its side buttons.
struct SilverPhoneFrame<Content: View>: View {
    let phone: SilverPhone
    let palette: SetupPalette
    /// Scales the website's deep drop shadow.
    var shadow = 1.0
    @ViewBuilder let content: Content

    private static func hex(_ v: UInt32) -> Color {
        Color(red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255)
    }
    private static func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Color {
        Color(red: r / 255, green: g / 255, blue: b / 255, opacity: a)
    }
    private static var metal: Gradient {
        let stops: [(UInt32, CGFloat)] = [(0xfdfdfd, 0), (0xc9ccd1, 0.09), (0xf1f2f4, 0.22), (0xb4b8be, 0.45),
                                          (0xe6e8eb, 0.62), (0xa9adb4, 0.82), (0xeef0f2, 0.93), (0xc3c6cb, 1)]
        return Gradient(stops: stops.map { .init(color: hex($0.0), location: $0.1) })
    }

    var body: some View {
        let w = phone.width, h = phone.height, px = phone.pixel
        let presence = Double(phone.presence)
        // Keep the hairlines visible on a small phone.
        let line = max(0.5, px)
        let style = RoundedCornerStyle.circular
        let body = RoundedRectangle(cornerRadius: phone.radius, style: style)
        let bezel = RoundedRectangle(cornerRadius: phone.bezelRadius, style: style)
        let glass = RoundedRectangle(cornerRadius: phone.glassRadius, style: style)
        // A 135° CSS gradient runs corner to corner at a true diagonal.
        let reach = (w + h) / 4
        let metal = LinearGradient(gradient: Self.metal,
                                   startPoint: UnitPoint(x: 0.5 - reach / w, y: 0.5 - reach / h),
                                   endPoint: UnitPoint(x: 0.5 + reach / w, y: 0.5 + reach / h))
        let buttons = phone.buttons
        let fade = min(1, presence * 2)
        ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                // The website's deep shadow is meant for a dark page.
                body.fill(palette.dark ? Self.rgb(0, 0, 10, 0.9 * shadow) : Color.black.opacity(0.3 * shadow))
                    .padding(20 * px)
                    .offset(y: 30 * px)
                    .blur(radius: 35 * px)
                body.inset(by: -0.75 * line).fill(palette.strong ? Color.primary.opacity(0.7) : Self.rgb(70, 74, 84, 0.9))
                body.fill(metal)
                body.stroke(Self.rgb(60, 64, 72, 0.35), lineWidth: phone.rim * 0.5)
                    .blur(radius: phone.rim * 0.375)
                    .clipShape(body)
                body.strokeBorder(Color.white.opacity(0.55), lineWidth: line)
                // Over the rim and under the bezel, as on the website.
                ForEach(buttons.indices, id: \.self) { i in
                    let f = buttons[i].frame
                    RoundedRectangle(cornerRadius: max(0.5, 2 * px), style: .circular)
                        .fill(finish(buttons[i].finish))
                        .frame(width: f.width, height: f.height)
                        .offset(x: f.minX, y: f.minY)
                        .opacity(Double(min(1, max(0, (h - f.maxY) / (phone.radius * 0.5)))))
                }
                bezel.fill(Self.rgb(40, 42, 48, 0.8)).padding(max(0, phone.rim - line))
                bezel.fill(Self.hex(0x050506))
                    .overlay { bezel.strokeBorder(Color.white.opacity(0.08), lineWidth: line) }
                    .padding(phone.rim)
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .opacity(fade)
            ZStack(alignment: .topLeading) {
                Color.black
                content
                Capsule().fill(.black)
                    .frame(width: phone.island.width, height: phone.island.height)
                    .offset(x: phone.island.minX, y: phone.island.minY)
                    .opacity(presence)
            }
            .frame(width: phone.glass.width, height: phone.glass.height, alignment: .topLeading)
            .clipShape(glass)
            .padding(phone.inset)
        }
        .frame(width: w, height: h, alignment: .topLeading)
    }

    private func finish(_ finish: SilverPhone.Button.Finish) -> LinearGradient {
        let (outer, inner): (UInt32, UInt32) = switch finish {
        case .left, .right: (0x9da1a8, 0xe9ebee)
        case .volume: (0xc4c7cc, 0xc4c7cc)
        case .camera: (0x8d9198, 0xd5d8dc)
        }
        let left = finish == .left || finish == .volume
        return LinearGradient(colors: [Self.hex(outer), Self.hex(inner)],
                              startPoint: left ? .leading : .trailing, endPoint: left ? .trailing : .leading)
    }
}
