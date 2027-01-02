// xcrun swiftc -swift-version 6 Mac/CorrectionPromptModel.swift Mac/IndicatorPlacement.swift Mac/IndicatorPresence.swift Mac/IndicatorDisplay.swift Tools/CorrectionPromptCheck.swift -o .build/correction-check
import CoreGraphics
import Foundation

@main struct CorrectionPromptCheck {
    @MainActor static func main() throws {
        countdown()
        editing()
        sessions()
        layout()
        print("Correction prompt countdown, editing, completion and placement checks passed.")
    }

    static func countdown() {
        var model = CorrectionPromptModel(phrase: "see you at noon", now: 100)
        let life = model.lifetime
        precondition(life >= 7 && life <= 15 && model.fraction(at: 100) == 1)
        precondition(CorrectionPromptModel(phrase: String(repeating: "word ", count: 200), now: 0).lifetime == 15)
        precondition(CorrectionPromptModel(phrase: String(repeating: "word ", count: 200), now: 0, extended: true).lifetime == 40)
        precondition(CorrectionPromptModel(phrase: "see you at noon", now: 0, extended: true).lifetime > life)

        model.tick(at: 100 + life - 0.1)
        precondition(model.answer == nil)
        model.tick(at: 100 + life + 0.01)
        precondition(model.answer == .dismissed)
        model.confirm()
        precondition(model.answer == .dismissed)

        // Hovering holds the countdown and leaving grants a little grace.
        var held = CorrectionPromptModel(phrase: "hello there", now: 0)
        held.setHovering(true, at: held.lifetime - 1)
        held.tick(at: 1000)
        precondition(held.answer == nil && !held.isCountingDown)
        held.setHovering(false, at: 1000)
        precondition(held.remaining(at: 1000) == CorrectionPromptModel.resumeGrace)
        held.tick(at: 1000 + CorrectionPromptModel.resumeGrace)
        precondition(held.answer == .dismissed)

        // Never times out mid-edit, even after the pointer leaves.
        var busy = CorrectionPromptModel(phrase: "hello there", now: 0)
        busy.setHovering(true, at: 1)
        busy.beginEditing(at: 1)
        busy.setHovering(false, at: 2)
        busy.update("hello their")
        busy.tick(at: 100_000)
        precondition(busy.isEditing && busy.answer == nil && !busy.isCountingDown)
        busy.escape(at: 100_000)
        precondition(busy.phase == .reviewing && busy.draft == "hello there")
        precondition(busy.remaining(at: 100_000) == busy.lifetime)
        busy.escape(at: 100_001)
        precondition(busy.answer == .dismissed)

        var under = CorrectionPromptModel(phrase: "hello", now: 0)
        under.beginEditing(at: 0)
        under.setHovering(true, at: 1)
        under.cancelEditing(at: 2)
        precondition(!under.isCountingDown)
        under.setHovering(false, at: 3)
        precondition(under.isCountingDown)
    }

    static func editing() {
        var model = CorrectionPromptModel(phrase: "  meet me\nat the  pear ", now: 0)
        precondition(model.phrase == "meet me at the pear")
        precondition(model.words.map(\.text) == ["meet", "me", "at", "the", "pear"])
        let pear = model.words[4].range
        precondition((model.phrase as NSString).substring(with: pear) == "pear")

        model.update("ignored")
        precondition(model.draft == model.phrase)
        model.beginEditing(selecting: pear, at: 1)
        precondition(model.selection == pear)
        model.confirm()
        precondition(model.isEditing)

        model.update("   \n")
        precondition(model.problem == .empty)
        model.submit()
        precondition(model.isEditing)
        model.update(String(repeating: "é", count: 2049))
        precondition(model.problem == .tooLong)
        model.submit()
        precondition(model.isEditing)
        model.update(String(repeating: "a", count: 4096))
        precondition(model.problem == nil)

        model.update("meet me at the pier\n")
        precondition(model.hasChanges)
        precondition(model.changedRanges.map { (model.draft as NSString).substring(with: $0) } == ["pier"])
        model.submit()
        precondition(model.answer == .corrected("meet me at the pier"))
        model.dismiss()
        precondition(model.answer == .corrected("meet me at the pier"))

        var same = CorrectionPromptModel(phrase: "sounds good", now: 0)
        same.beginEditing(selecting: NSRange(location: 5, length: 50), at: 0)
        precondition(same.selection == nil)
        same.update(" sounds  good ")
        same.submit()
        precondition(same.answer == .confirmed)

        var quick = CorrectionPromptModel(phrase: "sounds good", now: 0)
        quick.submit()
        precondition(quick.answer == .confirmed)

        var unwanted = CorrectionPromptModel(phrase: "garbled words", now: 0)
        unwanted.beginEditing(at: 1)
        unwanted.discard()
        precondition(unwanted.isEditing)
        unwanted.cancelEditing(at: 2)
        unwanted.discard()
        unwanted.confirm()
        precondition(unwanted.answer == .discarded && !unwanted.isCountingDown)
        precondition(CorrectionAnswer.discarded.revises && CorrectionAnswer.corrected("a").revises)
        precondition(!CorrectionAnswer.confirmed.revises && !CorrectionAnswer.dismissed.revises)

        let wide = CorrectionPromptModel(phrase: "👋 café time", now: 0)
        precondition(wide.words.allSatisfy { (wide.phrase as NSString).substring(with: $0.range) == $0.text })
        precondition(CorrectionPromptModel.normalized("a\u{7}b\u{F700}c\u{2028}d") == "a bc d")
    }

    @MainActor static func sessions() {
        let session = CorrectionPromptSession()
        var log: [String] = []
        session.dismiss()
        precondition(!session.isPresented)

        precondition(session.begin(phrase: "one", now: 0) { log.append("one \($0)") })
        precondition(session.isPresented)
        session.apply(teardown: { _ in
            precondition(!session.isPresented)
            log.append("teardown")
        }) { $0.confirm() }
        session.dismiss()
        session.apply { $0.dismiss() }
        precondition(log == ["teardown", "one confirmed"])

        log = []
        session.begin(phrase: "two", now: 0) { log.append("two \($0)"); session.dismiss() }
        precondition(session.begin(phrase: "three", now: 0) { log.append("three \($0)") })
        precondition(session.isPresented && session.model?.phrase == "three")
        session.dismiss()
        precondition(log == ["two dismissed", "three dismissed"])

        // A completion that presents again wins over the outer call.
        log = []
        session.begin(phrase: "a", now: 0) { _ in
            session.begin(phrase: "inner", now: 0) { log.append("inner \($0)") }
        }
        precondition(!session.begin(phrase: "outer", now: 0) { log.append("outer \($0)") })
        precondition(session.model?.phrase == "inner" && log == ["outer dismissed"])
        session.dismiss()

        log = []
        precondition(!session.begin(phrase: " \n", now: 0) { log.append("\($0)") })
        precondition(log == ["dismissed"] && !session.isPresented)
    }

    static func layout() {
        let displays = [
            CGRect(x: 0, y: 73, width: 1728, height: 1009),
            CGRect(x: -2233, y: -142, width: 2211, height: 1308),
            CGRect(x: 1728, y: 200, width: 980, height: 1780)
        ]
        for area in displays {
            let safe = area.insetBy(dx: 8, dy: 8)
            for step in 0...20 {
                let f = Double(step) / 20
                let cases: [([Double], CorrectionPromptLayout.Side)] =
                    [([f, 0], .above), ([f, 1], .below)]
                    + (step > 0 && step < 20 ? [([0, f], .right), ([1, f], .left)] : [])
                for (saved, side) in cases {
                    for active in [false, true] {
                        let pill = IndicatorPlacement.restore(saved, in: area).frame(in: area, active: active)
                        for height in [146.0, 246.0] {
                            let layout = CorrectionPromptLayout(pill: pill, size: CGSize(width: 392, height: height), in: area)
                            let card = layout.frame
                            precondition(layout.side == side)
                            precondition(safe.insetBy(dx: -0.001, dy: -0.001).contains(card))
                            precondition(!card.intersects(pill))
                            switch side {
                            case .above: precondition(card.minY > pill.maxY)
                            case .below: precondition(card.maxY < pill.minY)
                            case .right: precondition(card.minX > pill.maxX)
                            case .left: precondition(card.maxX < pill.minX)
                            }
                            // The pointer aims at the pill.
                            if side == .above || side == .below {
                                precondition((pill.minX...pill.maxX).contains(card.minX + layout.tail))
                            } else {
                                precondition((pill.minY...pill.maxY).contains(card.maxY - layout.tail))
                            }
                        }
                    }
                }
            }
        }
        // Beside a shared edge, the card stays on the pill's display.
        let arranged = [
            IndicatorDisplay(id: "main", frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                             visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 879)),
            IndicatorDisplay(id: "left", frame: CGRect(x: -2560, y: -200, width: 2560, height: 1440)),
            IndicatorDisplay(id: "above", frame: CGRect(x: 0, y: 982, width: 1920, height: 1080))
        ]
        for display in arranged {
            for saved in [[1, 0.5], [0, 0.5], [0.5, 0], [0.5, 1], [0, 1], [1, 0]] {
                let pill = IndicatorPlacement.restore(saved, in: display.visibleFrame).frame(in: display.visibleFrame, active: false)
                let found = IndicatorDisplay.nearest(to: pill, in: arranged)
                precondition(found == display)
                let card = CorrectionPromptLayout(pill: pill, size: CGSize(width: 392, height: 146), in: found!.visibleFrame).frame
                precondition(display.visibleFrame.contains(card))
            }
        }

        let tiny = CGRect(x: 0, y: 0, width: 300, height: 120)
        let squeezed = CorrectionPromptLayout(pill: CGRect(x: 8, y: 8, width: 52, height: 19),
                                              size: CGSize(width: 392, height: 200), in: tiny)
        precondition(tiny.contains(squeezed.frame))

        let canvas = CGRect(x: 100, y: 100, width: 400, height: 300)
        precondition(CorrectionPromptLayout.local(CGRect(x: 110, y: 350, width: 50, height: 20), in: canvas)
                     == CGRect(x: 10, y: 30, width: 50, height: 20))
        let a = CGRect(x: 0, y: 200, width: 48, height: 15), b = CGRect(x: 0, y: 0, width: 392, height: 180)
        for side in [CorrectionPromptLayout.Side.above, .below, .left, .right] {
            precondition(CorrectionPromptLayout.morph(from: a, to: b, side: side, progress: 0) == a)
            precondition(CorrectionPromptLayout.morph(from: a, to: b, side: side, progress: 1) == b)
        }
        precondition(CorrectionPromptLayout.morph(from: a, to: b, side: .above, progress: 0.4).maxY < a.minY)
        let over = CorrectionPromptLayout.morph(from: a, to: b, side: .above, progress: 1.05)
        precondition(over.width > b.width && over.midX == b.midX && over.midY == b.midY)
    }
}
