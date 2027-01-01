import CoreImage.CIFilterBuiltins
import SwiftUI

@MainActor struct ClipCode: View {
    static let size: CGFloat = 178
    typealias Symbol = (ink: Path, centers: [CGPoint])
    #if LIPSYNC_CLIP_PREVIEW
    static let preview = ClipPreview()
    static let available = true
    private static var symbol: Symbol? { preview.symbol }
    #else
    static var available: Bool { legacy != nil }
    /// The install link for the iPhone app, when this build has one.
    static let install = InstallLink.configured
    static let installSymbol: Symbol? = install.flatMap { render($0.url.absoluteString) }
    private static let symbol: Symbol? = legacy ?? installSymbol
    #endif
    static var points: [CGPoint] { symbol?.centers ?? [] }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let dark = scheme == .dark
        let increased = contrast == .increased
        let paper = RoundedRectangle(cornerRadius: 24, style: .continuous)
        if let symbol = Self.symbol {
            symbol.ink
                .fill(increased ? Color.black : Color(red: 0.075, green: 0.08, blue: 0.11),
                      style: FillStyle(eoFill: true))
                .frame(width: Self.size, height: Self.size)
                .background {
                    paper.fill(increased ? Color.white : Color(white: dark ? 0.80 : 0.985))
                        .overlay(paper.strokeBorder(.black.opacity(dark ? 0 : 0.063), lineWidth: 0.65))
                        .shadow(color: .black.opacity(dark ? 0 : 0.055), radius: 8, y: 3)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.label)
                .accessibilityAddTraits(.isImage)
        } else {
            #if LIPSYNC_CLIP_PREVIEW
            if !Self.preview.failed {
                ProgressView().controlSize(.small)
            }
            #endif
        }
    }

    #if !LIPSYNC_CLIP_PREVIEW
    private static var label: String {
        if legacy == nil, let install { return "QR code. Scan with your iPhone to get \(PairingChannel.current.appName) from \(install.storeName)." }
        return "Scan with your iPhone to open LipSync."
    }
    private static let legacy: Symbol? = {
        var link = Bundle.main.object(forInfoDictionaryKey: "LipSyncClipURL") as? String
        #if DEBUG
        link = ProcessInfo.processInfo.environment["LIPSYNC_CLIP_URL"] ?? link
        #endif
        guard let link, let url = URL(string: link, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host()?.isEmpty == false,
              url.user() == nil, url.password() == nil else { return nil }
        return render(link)
    }()
    #else
    private static let label = "Scan with your iPhone to open LipSync."
    #endif

    static func render(_ link: String) -> Symbol? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(link.utf8)
        generator.correctionLevel = "M"
        guard let output = generator.outputImage else { return nil }
        let width = Int(output.extent.width)
        var pixels = [UInt8](repeating: 255, count: width * width)
        CIContext().render(output, toBitmap: &pixels, rowBytes: width, bounds: output.extent,
                           format: .L8, colorSpace: nil)
        guard let first = pixels.firstIndex(where: { $0 < 128 }) else { return nil }
        let border = first / width
        let count = width - 2 * border
        guard count >= 21 else { return nil }
        let step = size / CGFloat(count + 9)
        let margin = 4.5 * step
        var path = Path()
        var centers = [CGPoint]()
        func tile(_ x: Int, _ y: Int, _ span: Int, inset: CGFloat, radius: CGFloat) {
            let rect = CGRect(x: margin + CGFloat(x) * step, y: margin + CGFloat(y) * step,
                              width: CGFloat(span) * step, height: CGFloat(span) * step)
                .insetBy(dx: step * inset, dy: step * inset)
            path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius * step, height: radius * step))
        }

        let end = count - 7
        for y in 0..<count {
            for x in 0..<count {
                guard pixels[(border + y) * width + x + border] < 128 else { continue }
                centers.append(CGPoint(x: (margin + (CGFloat(x) + 0.5) * step) / size,
                                       y: (margin + (CGFloat(y) + 0.5) * step) / size))
                if y < 7 && (x < 7 || x >= end) || x < 7 && y >= end { continue }
                tile(x, y, 1, inset: count <= 45 ? 0.083 : 0, radius: count <= 45 ? 0.415 : 0.16)
            }
        }
        for (x, y) in [(0, 0), (end, 0), (0, end)] {
            tile(x, y, 7, inset: 0, radius: 2.15)
            tile(x, y, 7, inset: 1, radius: 1.15)
            tile(x, y, 7, inset: 2, radius: 0.82)
        }
        return (path, centers)
    }
}
