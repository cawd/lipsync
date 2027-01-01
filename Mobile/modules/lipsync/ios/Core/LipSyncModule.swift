import ExpoModulesCore
import UIKit

private func onMain(_ work: @escaping @MainActor @Sendable (CoreController) -> Void) {
    DispatchQueue.main.async { MainActor.assumeIsolated { work(CoreController.shared) } }
}

private func command(_ promise: Promise, _ work: @escaping @MainActor @Sendable (CoreController) -> Bool) {
    onMain { promise.resolve(work($0)) }
}

private func later(_ promise: Promise, _ work: @escaping @MainActor @Sendable (CoreController) async -> Bool) {
    onMain { core in Task { @MainActor in promise.resolve(await work(core)) } }
}

private final class BadArgument: GenericException<String>, @unchecked Sendable {
    override var reason: String { param }
}

struct ConsentThemeRecord: Record {
    @Field var textColor: String?
    @Field var secondaryColor: String?
    @Field var accentColor: String?
    @Field var backgroundColor: String?
    @Field var scale: Double?
    @Field var align: String?
    @Field var cornerRadius: Double?
    @Field var buttonStyle: String?
}

struct PolicyRecord: Record {
    @Field var autoDiscover: Bool?
    @Field var autoReconnect: Bool?
}

public final class LipSyncModule: Module {
    private static func info() -> [String: Any] {
        let bundle = Bundle.main
        let channel = PairingChannel.current
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        return [
            "apiVersion": BridgeContract.apiVersion,
            "capabilities": BridgeContract.capabilities + DataHub.capabilities,
            "channel": channel.rawValue,
            "appName": channel.appName,
            "version": bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            "build": bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            "bundleId": bundle.bundleIdentifier ?? "",
            "simulator": simulator,
            "preview": LipSyncCore.previewName ?? NSNull(),
        ]
    }

    public func definition() -> ModuleDefinition {
        Name("LipSync")
        Constant("info") { Self.info() }
        Events("onSnapshot", "onCaption")

        let owner = UUID()
        OnCreate { [weak self] in
            let box = ModuleBox(self)
            onMain { core in
                LipSyncCore.install()
                core.attach(owner) { name, body in box.module?.sendEvent(name, body) }
            }
        }
        OnDestroy { onMain { $0.detach(owner) } }

        Function("getSnapshot") { BridgeJSON.object(CoreCache.shared.snapshot) }
        Function("getCaption") { BridgeJSON.object(CoreCache.shared.caption) }

        AsyncFunction("discover") { (p: Promise) in command(p) { $0.discover() } }
        AsyncFunction("retry") { (p: Promise) in command(p) { $0.retry() } }
        AsyncFunction("resume") { (p: Promise) in command(p) { $0.resume() } }
        AsyncFunction("disconnect") { (p: Promise) in command(p) { $0.disconnect() } }
        AsyncFunction("declineMac") { (id: String, p: Promise) in command(p) { $0.decline(id) } }
        AsyncFunction("forgetMac") { (p: Promise) in later(p) { await $0.forget() } }
        AsyncFunction("dismissStorageIssue") { (p: Promise) in
            onMain { $0.dismissIssue(); p.resolve(nil) }
        }

        AsyncFunction("startReading") { (mode: String, p: Promise) in
            guard mode == "hold" || mode == "handsFree" else { throw BadArgument("Unknown reading mode \(mode)") }
            command(p) { $0.startReading(hold: mode == "hold") }
        }
        AsyncFunction("lockReading") { (p: Promise) in command(p) { $0.lockReading() } }
        AsyncFunction("stopReading") { (discard: Bool?, p: Promise) in
            command(p) { $0.stopReading(discard: discard ?? false) }
        }

        AsyncFunction("setPolicy") { (policy: PolicyRecord, p: Promise) in
            let (discover, reconnect) = (policy.autoDiscover, policy.autoReconnect)
            onMain { p.resolve(BridgeJSON.object($0.setPolicy(autoDiscover: discover, autoReconnect: reconnect))) }
        }
        AsyncFunction("openSettings") { (p: Promise) in later(p) { await $0.openSettings() } }
        AsyncFunction("openAppStore") { (p: Promise) in later(p) { await $0.openAppStore() } }
        AsyncFunction("openURL") { (url: String, p: Promise) in later(p) { await $0.open(url) } }
        AsyncFunction("copyText") { (text: String, p: Promise) in
            command(p) { _ in
                UIPasteboard.general.string = text
                return true
            }
        }
        AsyncFunction("share") { (text: String, p: Promise) in command(p) { $0.share(text) } }
        Function("haptic") { (kind: String, intensity: Double?) in onMain { _ in Haptics.play(kind, intensity: intensity) } }

        View(ConsentView.self) {
            ViewName("ConsentView")
            Events("onHeight", "onApproved")
            Prop("promptId") { (view: ConsentView, id: String?) in view.promptID = id ?? "" }
            Prop("theme") { (view: ConsentView, t: ConsentThemeRecord?) in
                view.theme = t.map {
                    BridgeConsent.Theme(text: $0.textColor, secondary: $0.secondaryColor, accent: $0.accentColor,
                                        background: $0.backgroundColor, scale: $0.scale, align: $0.align,
                                        cornerRadius: $0.cornerRadius, buttonStyle: $0.buttonStyle)
                } ?? .init()
            }
            OnViewDidUpdateProps { (view: ConsentView) in view.refresh() }
        }
    }
}

private final class ModuleBox: @unchecked Sendable {
    weak var module: LipSyncModule?
    init(_ module: LipSyncModule?) { self.module = module }
}
