import AppKit
import SwiftUI

/// Automatic setup with the full iPhone app. One illustrated iPhone carries
/// every step. This view only presents state; pairing stays in `Viewer`.
struct NearbySetupView: View {
    enum Step: Hashable {
        case models, access, searching, code(String), preparing, connected, another, failed(String)
    }

    let step: Step
    let access: TypingAccess
    let updater: AppUpdater
    var models = ModelSetup.shared
    /// Lets a new user install the iPhone app during the download.
    var offersPhone = true
    var notice: String? = nil
    var macName = "Mac"
    /// The shortcut to suggest once connected, if one is active.
    var shortcut: String? = nil
    let start: () -> Void
    let cancel: () -> Void
    let dismiss: () -> Void
    let skipPhone: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var slowPreparing = false
    @State private var offersCancel = false
    @State private var longSearch = false
    @State private var introduced = NearbySetupView.playedIntro
    @State private var glow = false
    @MainActor private static var playedIntro = false

    private var appName: String { PairingChannel.current.appName }
    private var palette: SetupPalette { SetupPalette(scheme, contrast) }
    private var store: String? { ConnectPage.installStore }
    private var download: ModelSetupContent { ModelSetupContent(setup: models) }
    private var offersDrag: Bool { step == .access && access.offersDrag }
    @State private var narrow = false
    private var stacksActions: Bool { offersDrag && narrow }
    private var manual: Bool { access.openedSettings && !access.awaitsSettings }
    private var scene: AnyHashable {
        offersDrag ? AnyHashable("drag") : step == .models ? AnyHashable(download.phase) : AnyHashable(step)
    }

    var body: some View {
        SetupLayout(merged: step == .connected) { m in
            if reduceMotion {
                ZStack { stage(m).id(step).transition(SetupMotion.text(true)) }
            } else {
                stage(m)
            }
        } header: {
            if step != .connected && step != .models {
                UpdateButton(updater: updater)
                if canSkip {
                    Button(action: dismiss) {
                        Text("Skip")
                            .font(DesktopStyle.fieldLabel)
                            .padding(.horizontal, 6)
                            .frame(height: DesktopStyle.iconSize)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(DesktopActionAppearance())
                    .help("Continue to LipSync without connecting an iPhone")
                    .transition(.opacity)
                }
            }
        } title: {
            if !quiet {
                SetupTitle(title)
                    .id(title)
                    .transition(SetupMotion.text(reduceMotion, delay: step == .connected ? 0.3 : 0.18))
            }
        } detail: {
            if !quiet {
                Group {
                    if step == .models { download.block(reduceMotion) }
                    else {
                        SetupBlock(spacing: compactActions ? 12 : 16, actionHeight: stacksActions ? 56 : compactActions ? 24 : 36) { detail } actions: { actions }
                            .padding(.top, step == .access && access.settingsError == nil && !offersDrag ? 12 : 0)
                    }
                }
                .id(scene)
                .transition(SetupMotion.text(reduceMotion, delay: step == .connected ? 0.38 : 0.22))
            }
        } footer: {
            ZStack {
                if step == .models {
                    download.footer.transition(SetupMotion.text(reduceMotion))
                } else if step != .connected {
                    Label("No audio or video is stored", systemImage: "lock.fill")
                        .transition(SetupMotion.text(reduceMotion))
                }
            }
        }
        .animation(reduceMotion ? SetupMotion.fade : step == .connected ? SetupMotion.settle : SetupMotion.move,
                   value: scene)
        .task(id: step) { await follow(step) }
        .onChange(of: step) { announce() }
        .onGeometryChange(for: Bool.self) { $0.size.width < 400 } action: { narrow = $0 }
        .onDisappear { access.endDrag() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if step == .failed(NearbyReceiver.localNetworkDenied) { start() }
        }
    }

    /// A quick load goes straight from the code to success.
    private var quiet: Bool { step == .preparing && !slowPreparing }
    private var compactActions: Bool {
        switch step {
        case .searching, .code, .preparing, .connected: true
        case .access: offersDrag
        default: false
        }
    }
    private var canSkip: Bool {
        switch step {
        case .searching, .another, .failed: true
        default: false
        }
    }

    private func follow(_ step: Step) async {
        slowPreparing = false
        offersCancel = false
        longSearch = false
        do {
            switch step {
            case .access where !introduced:
                Self.playedIntro = true
                if reduceMotion { introduced = true; return }
                try await Task.sleep(for: .seconds(0.6))
                withAnimation(.easeOut(duration: 0.35)) { glow = true }
                introduced = true
                try await Task.sleep(for: .seconds(0.7))
                withAnimation(.easeInOut(duration: 0.8)) { glow = false }
            case .searching:
                try await Task.sleep(for: .seconds(30))
                withAnimation(.easeInOut(duration: 0.3)) { longSearch = true }
            case .preparing:
                try await Task.sleep(for: .seconds(0.25))
                slowPreparing = true
                try await Task.sleep(for: .seconds(2.75))
                offersCancel = true
            default: break
            }
        } catch {
            if Self.playedIntro { introduced = true; glow = false }
        }
    }

    private func announce() {
        let text = if case .failed(let message) = step { "\(title). \(message)" } else { title }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    // MARK: Stage

    private struct Arrangement {
        var phone: PhonePose
        var mac: CGFloat
        var macCenter: CGPoint
        var showsMac = true
        var showsPhone = true
    }

    private func iconSize(_ m: SetupMetrics) -> CGFloat { 112 * max(0.85, m.scale) }

    /// The install code during the download leaves room for its caption.
    private func downloadTop(_ m: SetupMetrics) -> CGFloat { m.compact ? 14 : 30 }
    private func downloadCode(_ m: SetupMetrics) -> CGFloat {
        min(156, SetupMetrics.code(fitting: m.stage - downloadTop(m) - 48, margin: 44))
    }

    private func arrange(_ m: SetupMetrics) -> Arrangement {
        let mid = m.size.width / 2, s = m.scale
        func pair(mac: CGFloat, phone: CGFloat, gap: CGFloat, y: CGFloat) -> Arrangement {
            let left = mid - (mac * 1.16 + gap + phone) / 2
            return Arrangement(phone: .centered(width: phone, x: left + mac * 1.16 + gap + phone / 2, y: y),
                               mac: mac, macCenter: CGPoint(x: left + mac * 0.58, y: y))
        }
        var a = pair(mac: 220 * s, phone: 84 * s, gap: 24 * s, y: m.middle)
        if offersDrag {
            a.showsMac = false
            a.showsPhone = false
            return a
        }
        if step == .access { return a }
        if step == .models {
            guard offersPhone else {
                return Arrangement(phone: .centered(width: 84 * s, x: mid, y: m.middle), mac: 250 * s,
                                   macCenter: CGPoint(x: mid, y: m.middle), showsPhone: false)
            }
            guard store != nil else { return pair(mac: 210 * s, phone: 80 * s, gap: 24 * s, y: m.middle - 16) }
            // The iPhone stands just in front of the Mac's corner.
            let phone = downloadCode(m) + 44, gap = -28 * s
            let mac = min(270 * s, (m.size.width - phone - gap - 48) / 1.16)
            a = pair(mac: mac, phone: phone, gap: gap, y: m.middle + 4)
            a.phone.top = downloadTop(m)
            return a
        }
        a.showsMac = false
        a.macCenter.x -= 160
        switch step {
        case .searching: a.phone = PhonePose(width: m.codeWidth, x: mid, top: m.codeTop)
        case .code, .preparing: a.phone = PhonePose(width: 276 * max(0.86, s), x: mid, top: m.compact ? 12 : 20)
        case .connected: a.phone = .centered(width: iconSize(m), x: mid, y: m.middle + 14, tile: 1)
        case .another: a.phone = .centered(width: 96 * s, x: mid, y: m.middle)
        default: a.phone = .centered(width: 88 * s, x: mid, y: m.middle)
        }
        return a
    }

    private var tone: SetupTone {
        switch step {
        case .code: .calm
        case .failed: .muted
        case .searching, .models: store == nil ? .vivid : .calm
        default: .vivid
        }
    }

    private func appear(_ delay: Double, scale: CGFloat = 1) -> AnyTransition {
        reduceMotion ? SetupMotion.text(true)
            : .asymmetric(insertion: .scale(scale: scale).combined(with: .opacity)
                            .animation(.easeOut(duration: 0.3).delay(delay)),
                          removal: .opacity.animation(.easeIn(duration: 0.12)))
    }

    private func stage(_ m: SetupMetrics) -> some View {
        let a = arrange(m), p = a.phone, icon = iconSize(m), mid = m.size.width / 2
        let downloading = step == .models
        return ZStack {
            MacArt(width: a.mac, tone: downloading ? download.tone : .calm,
                   drifts: downloading && download.phase == .working) {
                ZStack {
                    if downloading {
                        ModelMacScreen(content: download, width: a.mac).transition(SetupMotion.screen(reduceMotion))
                    } else {
                        typedLines(a.mac).transition(SetupMotion.screen(reduceMotion, delay: 0.2))
                    }
                }
            }
            .position(a.macCenter)
            .opacity(a.showsMac ? 1 : 0)
            .animation(reduceMotion ? SetupMotion.fade : .easeOut(duration: 0.3), value: a.showsMac)

            ZStack {
                if downloading && download.phase == .failed {
                    SetupBadge(symbol: "exclamationmark").transition(appear(0.15, scale: 0.8))
                }
            }
            .position(x: a.macCenter.x + (a.showsPhone && store != nil ? -1 : 1) * (a.mac / 2 - 2), y: a.macCenter.y + a.mac * 0.34 - 16)

            ZStack {
                if downloading && offersPhone && store == nil { InstallPhonePanel().transition(appear(0.1)) }
            }
            .position(x: mid, y: m.stage - 22)

            PhoneArt(pose: p, stage: m.stage, tone: tone, drifts: step == .searching || step == .preparing,
                     showsIcon: step == .connected) { w, visible in
                ZStack(alignment: .top) { screen(m, width: w, visible: visible) }
            }
            .opacity(a.showsPhone ? 1 : 0)

            ZStack {
                if offersDrag { AppDragIcon(access: access, size: icon).transition(appear(0.15, scale: 0.85)) }
            }
            .position(x: mid, y: m.middle)

            ZStack {
                if step == .connected { SetupBadge(symbol: "checkmark", tint: .green).transition(appear(0.6, scale: 0.6)) }
            }
            .position(x: mid + icon / 2 - 6, y: m.middle + 8 + icon / 2)

            ZStack {
                if case .failed(let message) = step {
                    SetupBadge(symbol: Self.failure(message).symbol).id(message).transition(appear(0.25, scale: 0.8))
                }
            }
            .position(x: mid + 44 * m.scale - 4, y: m.middle + 92 * m.scale - 14)
        }
        .frame(width: m.size.width, height: m.stage)
    }

    private func typedLines(_ width: CGFloat) -> some View {
        let unit = width / 220
        return VStack(alignment: .leading, spacing: 9 * unit) {
            ForEach(Array([0.9, 0.7, 0.45].enumerated()), id: \.offset) { i, length in
                HStack(spacing: 3 * unit) {
                    Capsule()
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: introduced ? 110 * unit * length : 0, height: 6 * unit)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.4).delay(Double(i) * 0.14), value: introduced)
                    if i == 2 {
                        Capsule().fill(SetupPalette.iris).frame(width: 2, height: 12 * unit)
                    }
                }
                .frame(height: 8 * unit)
            }
        }
        .padding(16 * unit)
        .frame(width: 150 * unit, alignment: .leading)
        .background(palette.stage.opacity(palette.dark ? 0.7 : 0.85),
                    in: RoundedRectangle(cornerRadius: 10 * unit, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
    }

    private func installCode(_ side: CGFloat) -> some View {
        ClipCode()
            .scaleEffect(side / ClipCode.size)
            .frame(width: side, height: side)
    }

    @ViewBuilder private func screen(_ m: SetupMetrics, width w: CGFloat, visible: CGFloat) -> some View {
        switch step {
        case .models where store != nil:
            VStack(spacing: 8) {
                installCode(downloadCode(m))
                InstallPhonePanel()
            }
            .padding(.top, SilverPhone(width: downloadCode(m) + 44).clearance + SetupMetrics.codeGap)
            .transition(SetupMotion.screen(reduceMotion))
        case .models:
            SetupIcon(size: w * 0.52)
                .frame(maxHeight: .infinity)
                .transition(SetupMotion.screen(reduceMotion))
        case .access, .another:
            SetupSwarm(ink: .white)
                .frame(width: w * 0.68, height: w * 0.48)
                .scaleEffect(glow ? 1.12 : 1)
                .shadow(color: .white.opacity(glow ? 0.9 : 0), radius: 8)
                .frame(maxHeight: .infinity)
                .transition(SetupMotion.screen(reduceMotion, delay: 0.2))
        case .failed:
            SetupSwarm(ink: .primary.opacity(0.14))
                .frame(width: w * 0.68, height: w * 0.48)
                .frame(maxHeight: .infinity)
                .transition(SetupMotion.screen(reduceMotion, delay: 0.2))
        case .searching:
            if store != nil {
                installCode(m.code)
                    .padding(.top, m.codeInset)
                    .transition(SetupMotion.screen(reduceMotion, delay: 0.22))
            } else {
                SetupIcon(size: min(visible * 0.5, 96 * max(0.8, m.scale)))
                    .frame(maxHeight: .infinity)
                    .padding(.top, SilverPhone(width: w).clearance / 2)
                    .transition(SetupMotion.screen(reduceMotion, delay: 0.2))
            }
        case .code(let code):
            // Mirrors what the iPhone shows: this Mac's name over the digits.
            VStack(spacing: m.compact ? 6 : 10) {
                VStack(spacing: 8) {
                    if !m.compact {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 26, weight: .light))
                    }
                    Text(verbatim: macName)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 200)
                }
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
                Text(verbatim: "\(code.prefix(code.count / 2)) \(code.suffix(code.count / 2))")
                    .font(.system(size: m.compact ? 36 : 42, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .tracking(1)
                    .fixedSize()
                    .accessibilityLabel("Pairing code \(code.map(String.init).joined(separator: " "))")
            }
            .frame(maxHeight: .infinity)
            .padding(.top, SilverPhone(width: w).clearance)
            .transition(reduceMotion ? SetupMotion.text(true)
                : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.2).delay(0.04)),
                              removal: .opacity.animation(.easeIn(duration: 0.15))))
        case .preparing, .connected:
            // The same wave rides along as the iPhone folds into the icon.
            let side = min(156, w * 0.727)
            ZStack {
                SetupSwarm(moving: step == .preparing, ink: .white)
                    .opacity(step == .connected ? 0 : 1)
                SetupSwarm()
                    .opacity(step == .connected ? 1 : 0)
            }
            .frame(width: side, height: side * 0.704)
            .frame(maxHeight: .infinity)
            .padding(.top, step == .connected ? 0 : SilverPhone(width: w).clearance / 2)
            .transition(SetupMotion.screen(reduceMotion, delay: step == .connected ? 0 : 0.15))
        }
    }

    // MARK: Text

    private var title: String {
        switch step {
        case .models: download.title
        case .access: "Setup \(appName)"
        case .searching: "Connect your iPhone"
        case .code: "Check the code"
        case .preparing: "Getting ready"
        case .connected: "iPhone connected"
        case .another: "Pair another iPhone"
        case .failed(let message): Self.failure(message).title
        }
    }

    @ViewBuilder private var detail: some View {
        switch step {
        case .models:
            EmptyView()
        case .access:
            if let error = access.settingsError { SetupDetail(verbatim: error) }
            else if offersDrag { SetupDetail(Text("Drag the icon into the list in System Settings")) }
        case .searching:
            if store != nil {
                SetupDetail(Text("Scan to get the \(strong(appName)) app"))
            } else {
                SetupDetail(Text("Open \(strong(appName)) on your iPhone"))
            }
        case .code:
            SetupDetail(Text("Tap \(strong("Allow Lip Reading")) on your iPhone"))
        case .preparing:
            SetupDetail(Text("Keep \(appName) open on your iPhone"))
        case .connected:
            if let shortcut {
                HStack(spacing: 6) {
                    SetupDetail(Text("Hold"))
                    SetupDetail(verbatim: shortcut).modifier(DesktopKeycap()).foregroundStyle(.primary)
                    SetupDetail(Text("to start"))
                }
                .accessibilityElement(children: .combine)
            } else {
                SetupDetail(Text("Hold the iPhone screen to read"))
            }
        case .another:
            SetupDetail(Text("This disconnects your iPhone. It stays paired\nuntil you pair the new one."))
        case .failed(ReadingSession.cancelledOnPhone):
            SetupDetail(Text("Setup was stopped on your iPhone"))
        case .failed(let message):
            SetupDetail(verbatim: message)
        }
    }

    private func strong(_ text: String) -> Text { Text(verbatim: text).fontWeight(.semibold) }

    @ViewBuilder private var actions: some View {
        switch step {
        case .models, .connected:
            EmptyView()
        case .access where offersDrag:
            // The manual route stays within reach.
            let row = stacksActions ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
            row {
                SetupSecondaryButton("Open Settings", action: access.beginDrag)
                SetupSecondaryButton("Show \(appName) in Finder", action: access.revealApp)
            }
        case .access:
            HStack(spacing: 12) {
                SetupPrimaryButton(manual ? "Open Settings" : "Allow Typing", action: access.beginDrag)
                    .help("Allow LipSync to type at the cursor in other apps")
                if manual {
                    SetupSecondaryButton("Show \(appName) in Finder", action: access.revealApp)
                        .transition(reduceMotion ? SetupMotion.text(true)
                            : .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.2)),
                                          removal: .opacity.animation(.easeIn(duration: 0.1))))
                }
            }
            // Reduce Motion moves the button at once. The Finder button keeps its own fade.
            .animation(reduceMotion ? .linear(duration: 0.001) : .smooth(duration: 0.3), value: manual)
        case .searching:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).scaleEffect(0.85)
                Text(verbatim: notice.map(SetupDetail.plain) ?? (longSearch ? "Keep Wi-Fi on for both devices" : "Looking for your iPhone…"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .accessibilityElement(children: .combine)
        case .code:
            HStack(spacing: 12) {
                SetupSecondaryButton("Not This iPhone", action: skipPhone)
                    .help("Look for another iPhone nearby")
                cancelButton
            }
        case .preparing:
            if offersCancel { cancelButton.transition(SetupMotion.text(reduceMotion, delay: 0)) }
        case .another:
            SetupPrimaryButton("Continue", action: start)
        case .failed(let message):
            HStack(spacing: 12) {
                if message == UpdateRequirement(device: .phone, appStore: nil).message,
                   let link = UpdateRequirement.appStoreLink(UpdateRequirement.configuredAppStore) {
                    SetupPrimaryButton("Open App Store") { NSWorkspace.shared.open(link) }
                    SetupSecondaryButton("Try Again", action: start)
                } else if message == NearbyReceiver.localNetworkDenied {
                    SetupPrimaryButton("Open Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!)
                    }
                    SetupSecondaryButton("Try Again", action: start)
                } else {
                    SetupPrimaryButton("Try Again", action: start)
                }
            }
        }
    }

    private var cancelButton: some View {
        SetupSecondaryButton("Cancel", action: cancel).keyboardShortcut(.cancelAction)
    }

    static func failure(_ message: String) -> (title: String, symbol: String) {
        switch message {
        case ReadingSession.cancelledOnPhone: ("Pairing cancelled", "xmark")
        case ReadingSession.pairingTimedOut: ("Pairing timed out", "clock")
        case ReadingSession.cameraDeniedOnPhone: ("Camera access is off", "video.slash")
        case NearbyReceiver.localNetworkDenied: ("Allow Local Network", "wifi.exclamationmark")
        case ReadingSession.noOtherPhoneMessage, ReadingSession.declinedOnPhone: ("No iPhone to pair", "iphone.slash")
        case UpdateRequirement(device: .phone, appStore: nil).message,
             UpdateRequirement(device: .mac, appStore: nil).message: ("Update needed", "arrow.down")
        case _ where message == ReadingSession.limitedOnPhone || message.hasPrefix("Too many pairing attempts"):
            ("Try again later", "hourglass")
        default: ("Unable to connect", "exclamationmark")
        }
    }
}
