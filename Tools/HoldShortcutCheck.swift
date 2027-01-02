// Run with sh Tools/test-phone-loopback.sh. Drives the shortcut monitor with
// simulated key state. No keystrokes are posted.
import AppKit
import Carbon.HIToolbox

@main struct HoldShortcutCheck {
    @MainActor static func main() async throws {
        var watch = HoldWatch()
        // Signals never seen down cannot end a hold.
        for _ in 0..<5 { precondition(!watch.lost(key: false, modifiers: false)) }
        for _ in 0..<1000 { precondition(!watch.lost(key: true, modifiers: true)) }
        precondition(!watch.lost(key: false, modifiers: true))
        precondition(!watch.lost(key: true, modifiers: true))
        precondition(!watch.lost(key: true, modifiers: false))
        precondition(watch.lost(key: true, modifiers: false))

        let json = #"{"code":\#(kVK_F19),"modifiers":\#(controlKey | optionKey | cmdKey | shiftKey),"key":"F19"}"#
        let shortcut = try JSONDecoder().decode(HoldShortcut.self, from: Data(json.utf8))
        let monitor = ShortcutMonitor()
        monitor.watchInterval = .milliseconds(5)
        var down = true
        var events = [String]()
        monitor.probe = { _, _ in (down, down) }
        try monitor.register(shortcut, pressed: { events.append("press") },
                             released: { events.append("release") }, cancelled: { events.append("cancel") })
        monitor.holdChanged(down: true)
        try await Task.sleep(for: .milliseconds(100))
        precondition(events == ["press"])
        down = false
        for _ in 0..<200 where events.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(events == ["press", "release"])
        monitor.holdChanged(down: false)
        precondition(events.count == 2)

        down = true
        monitor.holdChanged(down: true)
        monitor.cancelHold()
        monitor.holdChanged(down: false)
        precondition(events.suffix(2) == ["press", "cancel"])

        monitor.holdChanged(down: true)
        monitor.abandonHold()
        monitor.holdChanged(down: true)
        precondition(events.suffix(2) == ["press", "press"])
        monitor.unregister()
        precondition(events.last == "release")
        print("Held shortcut, lost key-up and cancel checks passed")
        try recording()
        try await loneHolds()
        print("Lone modifier recording, sides, delay, combinations and access checks passed")
    }

    static func flags(_ flag: NSEvent.ModifierFlags, _ side: UInt) -> NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: flag.rawValue | side)
    }

    static func key(_ code: Int, _ text: String, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: text, charactersIgnoringModifiers: text,
                         isARepeat: false, keyCode: UInt16(code))!
    }

    static func recording() throws {
        let left = flags(.option, 0x20), right = flags(.option, 0x40)
        precondition(ModifierKey.held(left) == [.leftOption] && ModifierKey.held(right) == [.rightOption])
        precondition(ModifierKey.held(flags(.option, 0x60)) == [.leftOption, .rightOption])
        precondition(ModifierKey.held(flags(.command, 0x10)) == [.rightCommand])
        precondition(ModifierKey.held(flags(.shift, 0x04)) == [.rightShift])
        precondition(ModifierKey.held(flags(.control, 0x2000)) == [.rightControl])
        // Sources without side bits fall back to the key that changed.
        precondition(ModifierKey.held(.command, changed: .rightCommand) == [.rightCommand])
        precondition(ModifierKey.held(.capsLock).isEmpty && ModifierKey(code: UInt16(kVK_CapsLock)) == nil)

        precondition(Set(ModifierKey.allCases.map(\.label)).count == 8)
        for key in ModifierKey.allCases {
            let shortcut = HoldShortcut(alone: key)
            let saved = try JSONDecoder().decode(HoldShortcut.self, from: JSONEncoder().encode(shortcut))
            precondition(saved == shortcut && saved.loneModifier == key && saved.label == key.label)
        }
        precondition(HoldShortcut.defaultValue.loneModifier == nil)

        // Recorded on release only.
        var recorder = LoneModifier()
        precondition(recorder.update([.rightOption]).0 == .began)
        let (step, chosen) = recorder.update([])
        precondition(step == .ended && chosen == .rightOption)
        // A key or a second modifier makes it a combination.
        _ = recorder.update([.leftCommand])
        recorder.spoil()
        precondition(recorder.update([]).0 == .none)
        _ = recorder.update([.leftControl])
        precondition(recorder.update([.leftControl, .leftOption]).0 == .spoiled)
        precondition(recorder.update([.leftOption]).0 == .none && recorder.update([]).0 == .none)
        precondition(recorder.update([.leftShift], busy: true).0 == .none && recorder.update([]).0 == .none)
        // The next clean press records again.
        _ = recorder.update([.leftShift])
        precondition(recorder.update([]).0 == .ended)

        // Combinations record as before.
        let combo = HoldShortcut(event: key(kVK_Space, " ", [.control, .option]))
        precondition(combo == .defaultValue)
        precondition(HoldShortcut(event: key(kVK_Space, " ", [.shift])) == nil)
    }

    @MainActor static func loneHolds() async throws {
        let monitor = ShortcutMonitor()
        monitor.loneListens = false
        monitor.loneWait = .milliseconds(20)
        monitor.watchInterval = .milliseconds(5)
        var events = [String](), input: UInt32 = 0, mouse = false, down = true
        monitor.inputCount = { input }
        monitor.mouseHeld = { mouse }
        monitor.probe = { _, _ in (false, down) }
        let shortcut = HoldShortcut(alone: .rightOption)
        func register() throws {
            try monitor.register(shortcut, pressed: { events.append("press") },
                                 released: { events.append("release") }, cancelled: { events.append("cancel") })
        }
        func settle() async throws { try await Task.sleep(for: .milliseconds(120)) }
        func expect(_ wanted: [String], line: UInt = #line) {
            precondition(events == wanted, "line \(line): \(events)")
            events = []
        }

        monitor.loneAccess = { false }
        do { try register(); preconditionFailure("Bound without access") } catch is ShortcutMonitor.NeedsAccess {}
        precondition(monitor.awaitsAccess)
        monitor.loneAccess = { true }
        try register()
        precondition(!monitor.awaitsAccess)

        // The other side and quick taps do nothing.
        monitor.loneChanged([.leftOption]); try await settle(); monitor.loneChanged([])
        monitor.loneChanged([.rightOption]); monitor.loneChanged([])
        try await settle()
        expect([])

        monitor.loneChanged([.rightOption]); try await settle()
        expect(["press"])
        monitor.loneChanged([])
        expect(["release"])

        // Combinations before the delay never start.
        monitor.loneChanged([.rightOption]); monitor.loneInterrupted(); try await settle(); monitor.loneChanged([])
        monitor.loneChanged([.leftShift]); monitor.loneChanged([.leftShift, .rightOption])
        monitor.loneChanged([.rightOption]); try await settle(); monitor.loneChanged([])
        monitor.loneChanged([.rightOption]); input += 1; try await settle(); monitor.loneChanged([])
        mouse = true
        monitor.loneChanged([.rightOption]); try await settle(); monitor.loneChanged([])
        mouse = false
        expect([])

        // Combinations after it cancel.
        monitor.loneChanged([.rightOption]); try await settle()
        monitor.loneInterrupted(); monitor.loneChanged([])
        expect(["press", "cancel"])
        monitor.loneChanged([.rightOption]); try await settle()
        monitor.loneChanged([.rightOption, .leftCommand]); monitor.loneChanged([])
        expect(["press", "cancel"])
        monitor.loneChanged([.rightOption]); try await settle()
        input += 1; monitor.loneChanged([])
        expect(["press", "cancel"])
        monitor.loneChanged([.rightOption]); try await settle()
        input += 1; try await settle(); monitor.loneChanged([])
        expect(["press", "cancel"])

        // A lost release ends the hold and the next press works.
        monitor.loneChanged([.rightOption]); try await settle()
        down = false; try await settle()
        expect(["press", "release"])
        down = true
        monitor.loneChanged([.rightOption]); try await settle()
        monitor.unregister()
        expect(["press", "release"])

        try register()
        monitor.loneChanged([.rightOption])
        monitor.unregister()
        try await settle()
        expect([])
    }
}
