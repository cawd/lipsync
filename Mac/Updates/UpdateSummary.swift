import Foundation

/// What the version row in Settings shows beside the installed version.
struct UpdateSummary: Equatable {
    enum Mark: Equatable { case none, done, working, progress(Double), paused }

    /// A few words beside the action. Nil before the first check.
    var status: String?
    var mark = Mark.none
    /// A full sentence that needs its own line under the version.
    var detail: String?
    var failed = false
    var action = "Check Now"
    var actionLabel = "Check for updates"
    var actionHelp = "Check for updates"
    var prominent = false
}

extension UpdateConfiguration {
    /// The installed version without the app name.
    var shortVersion: String {
        (version ?? build).map { "Version \($0)" } ?? "Version unknown"
    }

    /// The full version, with the build number the short form leaves out.
    var versionDetail: String {
        guard let version else { return build.map { "Build \($0)" } ?? "Version unknown" }
        return "Version \(version)" + (build.map { ", build \($0)" } ?? "")
    }
}

extension AppUpdater {
    var summary: UpdateSummary {
        var summary = UpdateSummary()
        if let update {
            summary.action = update.informational ? "View Update" : "Install"
            summary.actionLabel = update.informational ? "View update \(updateLabel)" : "Install update \(updateLabel) and relaunch"
            summary.actionHelp = update.informational ? "View \(updateLabel)" : "Install \(updateLabel) and relaunch"
        }
        switch phase {
        case .unavailable:
            summary.status = "Unavailable in this build"
            summary.actionHelp = status
        case .idle:
            break
        case .checking:
            summary.status = "Checking…"
            summary.mark = .working
        case .upToDate(nil):
            summary.status = "Up to date"
            summary.mark = .done
        case .upToDate(let note?):
            summary.detail = note
        case .available:
            summary.status = isPrepared ? "\(updateLabel) ready" : "\(updateLabel) available"
            summary.prominent = true
        case .downloading(let progress):
            summary.status = "Downloading" + (progress.map { " \(Int(($0 * 100).rounded(.down)))%" } ?? "…")
            summary.mark = progress.map { .progress($0) } ?? .working
        case .preparing:
            summary.status = "Preparing…"
            summary.mark = .working
        case .waitingForReading:
            summary.status = "Relaunches after this reading"
            summary.mark = .paused
        case .relaunching:
            summary.status = "Relaunching…"
            summary.mark = .working
        case .failed(let message):
            summary.detail = message
            summary.failed = true
            summary.action = "Try Again"
            summary.actionLabel = update == nil ? "Try checking for updates again" : "Try installing \(updateLabel) again"
            summary.actionHelp = update == nil ? "Check for updates again" : "Try installing \(updateLabel) again"
        }
        return summary
    }
}
