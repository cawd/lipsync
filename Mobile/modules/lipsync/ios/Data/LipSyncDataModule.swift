import ExpoModulesCore
import Foundation

/// Carries the module to other threads only to emit events.
private final class DataEmitter: @unchecked Sendable {
    weak var module: LipSyncDataModule?
    init(_ module: LipSyncDataModule) { self.module = module }
}

public final class LipSyncDataModule: Module {
    private let owner = UUID()

    public override func didCreate() {
        let emitter = DataEmitter(self)
        DataLink.shared.claim(owner) { event, value in emitter.module?.emit(event: event, payload: value) }
        onMain {
            DataHub.shared.install()
            DataHub.shared.subscribe(nil)
        }
    }

    public override func willDestroy() {
        if DataLink.shared.release(owner) { onMain { DataHub.shared.subscribe(nil) } }
    }

    public override func didStartListening(event: String) { DataLink.shared.listen(owner, to: event, true) }
    public override func didStopListening(event: String) { DataLink.shared.listen(owner, to: event, false) }

    public func definition() -> ModuleDefinition {
        Name("LipSyncData")
        Events("onMotion", "onMessage", "onRaw")

        AsyncFunction("subscribeMotion") { (options: [String: Any]?) throws -> Bool in
            guard let parsed = try motionOptions(options ?? [:]) else { return false }
            MainActor.assumeIsolated { DataHub.shared.subscribe(parsed) }
            return true
        }.runOnQueue(.main)

        AsyncFunction("unsubscribeMotion") {
            MainActor.assumeIsolated { DataHub.shared.subscribe(nil) }
        }.runOnQueue(.main)

        Function("signalNames") { DataLink.shared.signalNames() }
        Function("getMesh") { DataValue(DataLink.shared.mesh()) }
        Function("getMeshIndices") { DataValue(DataLink.shared.indices()) }
        Function("getStats") { DataValue(DataLink.shared.stats()) }

        AsyncFunction("setFeatures") { (features: [String]) -> Bool in
            DataLink.shared.setFeatures(features)
        }.runOnQueue(.main)

        AsyncFunction("send") { (topic: String, data: DataJSON, promise: Promise) in
            MainActor.assumeIsolated { DataHub.shared.follow() }
            DataLink.shared.send(topic: topic, json: data.text) { promise.resolve($0) }
        }.runOnQueue(.main)

        AsyncFunction("sendRaw") { (tag: Double, base64: String, promise: Promise) in
            MainActor.assumeIsolated { DataHub.shared.follow() }
            DataLink.shared.sendRaw(tag: tag, base64: base64) { promise.resolve($0) }
        }.runOnQueue(.main)

        Function("pending") { DataValue(.array(DataLink.shared.pending().map(\.content))) }

        View(DataSwarmView.self) {
            ViewName("SwarmView")
            Prop("expanded") { (view: DataSwarmView, value: Bool?) in view.expanded = value }
            Prop("live") { (view: DataSwarmView, value: Bool?) in view.live = value }
            Prop("drive") { (view: DataSwarmView, value: [String: Double]?) in
                view.drive = value.map {
                    let drive = ChannelSwarmLook.drive(activity: $0["activity"], opening: $0["opening"],
                                                       lateral: $0["lateral"])
                    return LipMotion.Response(activity: drive.activity, opening: drive.opening, lateral: drive.lateral)
                }
            }
            Prop("gain") { (view: DataSwarmView, value: Double?) in view.gain = value }
            Prop("speed") { (view: DataSwarmView, value: Double?) in view.speed = value }
            Prop("hue") { (view: DataSwarmView, value: Double?) in view.hue = value }
            Prop("intensity") { (view: DataSwarmView, value: Double?) in view.intensity = value }
            Prop("onLight", false) { (view: DataSwarmView, value: Bool) in view.onLight = value }
            Prop("fps") { (view: DataSwarmView, value: Double?) in view.fps = value }
            Prop("reduceMotion") { (view: DataSwarmView, value: Bool?) in view.reduceMotion = value }
            OnViewDidUpdateProps { (view: DataSwarmView) in view.apply() }
        }

        View(DataMeshView.self) {
            ViewName("FaceMeshPreview")
            Prop("mirrored", true) { (view: DataMeshView, value: Bool) in view.mirrored = value }
            Prop("mouthOnly", false) { (view: DataMeshView, value: Bool) in view.mouthOnly = value }
            OnViewDidUpdateProps { (view: DataMeshView) in view.apply() }
        }
    }
}

private func onMain(_ work: @escaping @MainActor @Sendable () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(work) }
    else { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
}

/// Throws on wrong types. Nil refuses values out of bounds.
private func motionOptions(_ options: [String: Any]) throws -> ChannelMotionOptions? {
    func value(_ key: String) -> Any? {
        guard let value = options[key], !(value is NSNull) else { return nil }
        return value
    }
    var rate: Double?
    if let raw = value("hz") {
        guard type(of: raw) == Double.self, let number = raw as? Double else {
            throw invalidDataArgument("hz must be a number")
        }
        rate = number
    }
    var pose = false
    if let raw = value("pose") {
        guard type(of: raw) == Bool.self, let flag = raw as? Bool else {
            throw invalidDataArgument("pose must be a boolean")
        }
        pose = flag
    }
    var signals = ChannelMotionOptions.Signals.none
    if let raw = value("signals") {
        if let all = raw as? String {
            guard all == "*" else { return nil }
            signals = .all
        } else if let names = raw as? [String] {
            signals = .named(names)
        } else {
            throw invalidDataArgument("signals must be a list of names or \"*\"")
        }
    }
    return ChannelMotionOptions(rate: rate, signals: signals, pose: pose)
}
