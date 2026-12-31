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
        monitor.bindHandsFreeEscape {}
        monitor.unregister()
        precondition(events.last == "release")
        monitor.bindHandsFreeEscape(nil)
        monitor.bindHandsFreeEscape {}
        monitor.bindHandsFreeEscape(nil)
        print("Held shortcut, lost key-up, cancel and hands-free Escape checks passed")
    }
}
