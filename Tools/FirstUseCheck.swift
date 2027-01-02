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
        // At true size the screen is 402 by 874 points.
        let phone = SilverPhone(width: 433.88)
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.1 }
        precondition(near(phone.glass.width, 402) && near(phone.glass.height, 874) && near(phone.height, 905.87))
        precondition(near(phone.rim, 7.25) && near(phone.inset, 15.94))
        precondition(near(phone.radius, 78.35) && near(phone.bezelRadius, 72.47) && near(phone.glassRadius, 65.42))
        precondition(near(phone.island.midX, phone.glass.width / 2) && near(phone.island.minY, 13.98))
        precondition(near(phone.island.width, 125.36) && near(phone.island.height, 36.66))
        precondition(near(SilverPhone.contentTop * phone.width, phone.inset + phone.clearance))
        // The corner curve passes 3.8 mm in on the diagonal.
        let outline = phone.outline(in: CGRect(x: 0, y: 0, width: phone.width, height: phone.height), inset: 0)
        let diagonal = 3.8 * phone.millimeter
        precondition(!outline.contains(CGPoint(x: diagonal - 1, y: diagonal - 1)))
        precondition(outline.contains(CGPoint(x: diagonal + 1, y: diagonal + 1)))
        precondition(outline.contains(CGPoint(x: phone.width - diagonal - 1, y: phone.height - diagonal - 1)))
        precondition(phone.buttons.map(\.left) == [true, true, true, false])
        for (button, (top, length)) in zip(phone.buttons, [(186.17, 41.67), (258.64, 67.63), (344.39, 67.63), (281.89, 106.89)]) {
            let f = button.frame
            precondition(near(f.minY, top) && near(f.height, length))
            // Every button peeks out from behind the body.
            precondition(button.left ? near(f.minX, -2.72) && f.maxX > 0 : near(f.maxX, phone.width + 2.72) && f.minX < phone.width)
            precondition(f.minY > phone.cornerExtent(inset: 0) && f.maxY < phone.height - phone.cornerExtent(inset: 0))
        }
        // Camera Control is flush with the body.
        let camera = phone.cameraControl
        precondition(near(camera.maxX, phone.width) && camera.width <= phone.rim)
        precondition(near(camera.minY, 542.58) && near(camera.height, 103.26))
        // The status box's small iPhone keeps a visible rim and buttons.
        for width: CGFloat in [48, 60] {
            let small = SilverPhone(width: width)
            precondition(small.rim >= 1.25 && small.inset - small.rim >= 1.25 && small.buttons[0].frame.minX <= -0.9)
            precondition(small.buttons[0].frame.minY > small.cornerExtent(inset: 0))
        }
        // Install codes sit on phones with true proportions.
        precondition(SilverPhone(width: 110).detail == 1)
        // Folding ends as a bare square.
        let tile = SilverPhone(width: 112, tile: 1)
        precondition(tile.inset == 0 && abs(tile.height - 112) < 0.01 && abs(tile.glassRadius - tile.radius) < 0.01)
        precondition(tile.protrusion == 0 && tile.cornerExtent(inset: 0) < 56)
        precondition(SilverPhone(width: 112, tile: 0.5).height < SilverPhone(width: 112).height)

        print("First use checks passed")
    }
}
