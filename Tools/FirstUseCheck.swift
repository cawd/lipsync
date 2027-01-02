import CoreGraphics
import Foundation

@main struct FirstUseCheck {
    static func main() {
        typealias S = FirstUseStage
        func stage(_ phase: S.Phase, empty: Bool = true, celebrating: Bool = false,
                   _ source: S.Source = .mac) -> S? {
            S.current(phase: phase, empty: empty, celebrating: celebrating, source: source)
        }
        precondition(stage(.away) == nil && stage(.ready, empty: false) == nil)
        precondition(stage(.ready) == .idle)
        let held = stage(.holding, .phone)!
        precondition(held.holds(.phone) && !held.holds(.mac) && held.dims(.mac) && !held.dims(.phone))
        let released = stage(.finishing, .mac)!
        precondition(!released.holds(.mac) && released.dims(.phone))
        precondition(!stage(.holding, .other)!.dims(.mac))
        precondition(stage(.ready, empty: false, celebrating: true) == .success)

        precondition(S.idle.offersChoice && !held.offersChoice && !released.offersChoice
                     && !stage(.holding, .other)!.offersChoice && !S.success.offersChoice)

        typealias P = FirstUsePrompt
        precondition(P(message: "No words recognized.").title == "No words recognized")
        precondition(P(message: "No words recognized.").detail != nil)
        precondition(P(message: "Try a slightly longer phrase.").detail == P.how)
        precondition(P(message: "Tracking lost. Try again.").detail == P(message: "No words recognized.").detail)
        precondition(P(message: "Tracking changed. Face the camera and try again.")
                     == P(title: "Tracking changed", detail: "Face the camera and try again"))
        precondition(P(message: "Video stopped.").title == "Video stopped")
        precondition(P(message: "Paused").title == "Paused")

        // Default, smallest and a large window.
        let areas = [CGSize(width: 676, height: 330), CGSize(width: 312, height: 260), CGSize(width: 1800, height: 1100)]
        for area in areas {
            for cards in [1, 2] {
                let m = FirstUseMetrics(size: area, cards: cards)
                precondition(m.width <= area.width && m.height <= area.height && m.stage.height > 150)
                precondition(m.phone.width < m.card)
            }
        }

        precondition(FirstUseMetrics.height(available: 300, room: 330) == 300)
        precondition(FirstUseMetrics.height(available: 40, room: 330) == 220)
        precondition(FirstUseMetrics.height(available: 40, room: 200) == 200)
        // The draft's text is 60 pt in a resting box.
        precondition(FirstUseMetrics.draftLimit(360, room: 330) == 170)
        precondition(FirstUseMetrics.draftLimit(290, room: 260) == 100)
        precondition(FirstUseMetrics.draftLimit(100, room: 600) == 100)

        let standard = HoldShortcut.defaultValue
        precondition(standard.keys == [59, 58, 49] && standard.keyName == "Space")
        precondition(HoldShortcut(alone: .rightCommand).keys == [54])
        let map = KeyboardMap(codes: standard.keys, name: standard.keyName)
        precondition(map.pressed.map(\.code) == [59, 58, 49] && map.pressed.map(\.order) == [0, 1, 2])
        for row in 0..<5 {
            let keys = map.keys.filter { $0.frame.minY == CGFloat(row) }
            precondition(abs(keys.last!.frame.maxX - KeyboardMap.width) < 0.001)
        }
        // Command sits between option and space, and nothing lies below.
        let command = map.keys.first { $0.code == 55 }!
        precondition(command.order == nil && command.frame.minX == map.pressed[1].frame.maxX
                     && command.frame.maxX == map.pressed[2].frame.minX)
        precondition(map.keys.allSatisfy { $0.frame.maxY <= KeyboardMap.rows })

        // The recorded name wins, and other keys follow the layout.
        let custom = KeyboardMap(codes: [59, 56, 6], name: "Y") { $0 == 16 ? "Z" : nil }
        precondition(custom.pressed.last!.label == "Y" && custom.keys.first { $0.code == 16 }!.label == "Z")
        // A far key with no control uses the nearer modifiers.
        precondition(KeyboardMap(codes: [55, 35], name: "P").pressed.map(\.code) == [54, 35])
        precondition(KeyboardMap(codes: [55, 2], name: "D").pressed.map(\.code) == [55, 2])

        var shortcuts: [[UInt16]] = [standard.keys, [62], [83], [59, 83], [59, 58, 56, 55, 42], [58, 24], [55, 49]]
        shortcuts += ModifierKey.allCases.map { [$0.code] }
        for key in map.keys where key.kind == .character { shortcuts.append([59, 58, key.code!]) }
        for codes in shortcuts {
            let map = KeyboardMap(codes: codes, name: "K")
            precondition(map.pressed.count == codes.count, "\(codes)")
            for area in areas {
                let size = FirstUseMetrics(size: area, cards: 2).stage
                let f = map.framing(in: size)
                precondition(f.visible.insetBy(dx: -0.01, dy: -0.01).contains(map.focus), "\(codes) \(size) \(f)")
                precondition(f.visible.maxY > KeyboardMap.rows && f.visible.maxY < KeyboardMap.rows + 4)
            }
        }
        let phone = SilverPhone(width: 300)
        precondition(abs(phone.glass.width - 274.8) < 0.01 && abs(phone.height - 622.59) < 0.01)
        precondition(phone.buttons.count == 7)
        for button in phone.buttons {
            let f = button.frame
            // Every button peeks out from behind the body.
            precondition(f.minX < 0 ? f.maxX > 0 : f.maxX > 300 && f.minX < 300)
            precondition(f.minY > phone.radius && f.maxY < phone.height - phone.radius)
        }
        precondition(abs(phone.island.midX - phone.glass.width / 2) < 0.01)
        precondition(abs(phone.glassRadius - 41.4) < 0.1 && abs(phone.bezelRadius - 48.6) < 0.01)
        precondition(abs(SilverPhone.contentTop * 300 - phone.inset - phone.clearance) < 0.01)
        // The status box's small iPhone keeps a visible rim and buttons.
        let small = SilverPhone(width: 48)
        precondition(small.rim >= 1.25 && small.inset > small.rim && small.buttons[0].frame.minX <= -1)
        // Folding ends as a bare square.
        let tile = SilverPhone(width: 112, tile: 1)
        precondition(tile.inset == 0 && abs(tile.height - 112) < 0.01 && abs(tile.glassRadius - tile.radius) < 0.01)
        precondition(SilverPhone(width: 112, tile: 0.5).height < SilverPhone(width: 112).height)

        print("First use checks passed")
    }
}
