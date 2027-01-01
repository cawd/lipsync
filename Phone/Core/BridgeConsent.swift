import Foundation

/// Rules that keep the native consent view honest wherever script places it.
enum BridgeConsent {
    static let minimumWidth = 240.0
    static let dwell = 0.5
    static let fallbackDelay = 1.5
    static let minimumContrast = 4.5

    struct Placement: Equatable {
        var width: Double
        var height: Double
        var requiredHeight: Double
        var onScreen: Bool
        var unobscured: Bool
        var opacity: Double
        var transformed: Bool
        /// Inside a scroll view too short to show everything at once, as in
        /// landscape or at large text sizes. `onScreen` then covers the visible part.
        var scrolls = false
    }

    /// Whether a scroll viewport may stand in for full visibility.
    static func scrollable(content: Double, viewport: Double) -> Bool {
        viewport >= 120 && content > viewport
    }

    static func acceptable(_ p: Placement) -> Bool {
        p.width >= minimumWidth && p.requiredHeight > 0 && p.height >= p.requiredHeight - 1
            && p.onScreen && p.unobscured && p.opacity >= 0.95 && !p.transformed
    }

    /// Tracks how long the view has been continuously acceptable.
    struct Dwell {
        private var since: Double?
        mutating func update(_ ok: Bool, at time: Double) {
            if !ok { since = nil } else if since == nil { since = time }
        }
        func ready(at time: Double) -> Bool {
            guard let since else { return false }
            return time - since >= BridgeConsent.dwell
        }
    }

    /// Decides when native code must show its own consent sheet.
    struct Watchdog {
        private var prompt: String?
        private var missingSince: Double?
        private(set) var showingFallback = false

        mutating func update(prompt current: String?, visible: Bool, at time: Double) -> Bool {
            if current != prompt {
                prompt = current
                missingSince = nil
                showingFallback = false
            }
            guard current != nil else { return false }
            // Once shown, the fallback stays until this prompt ends.
            if showingFallback { return true }
            if visible {
                missingSince = nil
                return false
            }
            let start = missingSince ?? time
            missingSince = start
            if time - start >= BridgeConsent.fallbackDelay { showingFallback = true }
            return showingFallback
        }
    }

    struct RGB: Equatable {
        var r, g, b: Double
        static let black = RGB(r: 0, g: 0, b: 0)
        static let white = RGB(r: 1, g: 1, b: 1)

        /// Accepts #RGB, #RRGGBB and opaque #RRGGBBFF.
        init?(hex: String?) {
            guard var text = hex?.trimmingCharacters(in: .whitespaces), text.hasPrefix("#") else { return nil }
            text.removeFirst()
            if text.count == 3 { text = text.map { "\($0)\($0)" }.joined() }
            if text.count == 8 {
                guard text.suffix(2).lowercased() == "ff" else { return nil }
                text.removeLast(2)
            }
            guard text.count == 6, text.allSatisfy(\.isHexDigit), let value = UInt32(text, radix: 16) else { return nil }
            self.init(r: Double(value >> 16 & 255) / 255, g: Double(value >> 8 & 255) / 255, b: Double(value & 255) / 255)
        }

        init(r: Double, g: Double, b: Double) { (self.r, self.g, self.b) = (r, g, b) }

        var luminance: Double {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }

        func contrast(with other: RGB) -> Double {
            let (a, b) = (luminance, other.luminance)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }

        func mixed(_ other: RGB, _ t: Double) -> RGB {
            RGB(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t)
        }

        /// The color itself, or the nearest mix toward black or white that is legible.
        func legible(on background: RGB, minimum: Double = BridgeConsent.minimumContrast) -> RGB {
            if contrast(with: background) >= minimum { return self }
            let target = RGB.white.contrast(with: background) >= RGB.black.contrast(with: background) ? RGB.white : .black
            for step in 1...20 {
                let candidate = mixed(target, Double(step) / 20)
                if candidate.contrast(with: background) >= minimum { return candidate }
            }
            return target
        }
    }

    struct Theme: Equatable {
        var text = RGB.white
        var secondary = RGB(r: 0.62, g: 0.62, b: 0.65)
        var accent: RGB?
        var background = RGB.black
        var scale = 1.0
        var leading = false
        var cornerRadius: Double?
        var buttonStyle = "glass"

        init() {}

        init(text: String?, secondary: String?, accent: String?, background: String?,
             scale: Double?, align: String?, cornerRadius: Double?, buttonStyle: String?) {
            let base = RGB(hex: background) ?? .black
            self.background = base
            self.text = (RGB(hex: text) ?? .white).legible(on: base)
            let fallback = self.text.mixed(base, 0.38)
            self.secondary = (RGB(hex: secondary) ?? fallback).legible(on: base)
            self.accent = RGB(hex: accent)
            if let scale, scale.isFinite { self.scale = min(1.3, max(0.85, scale)) }
            leading = align == "leading"
            if let cornerRadius, cornerRadius.isFinite { self.cornerRadius = min(40, max(0, cornerRadius)) }
            if let buttonStyle, ["glass", "filled", "bordered"].contains(buttonStyle) { self.buttonStyle = buttonStyle }
        }
    }
}
