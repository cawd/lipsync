import AppKit
import SwiftUI

/// Appears beside the connection indicator while an update is on offer.
struct UpdateButton: View {
    let updater: AppUpdater
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsNotice = false

    private var notice: String? {
        if updater.phase == .waitingForReading { return "Updates after this reading" }
        return updater.failure
    }

    private var help: String {
        switch updater.phase {
        case .available:
            updater.update?.informational == true ? "View \(updater.configuration.name) \(updater.updateLabel)"
                : "Install \(updater.configuration.name) \(updater.updateLabel) and relaunch"
        case .failed(let message): "\(message) Click to try again."
        default: updater.status
        }
    }

    var body: some View {
        if updater.showsButton {
            HStack(spacing: 2) {
                if showsNotice, let notice {
                    Text(notice)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .transition(.opacity)
                        .accessibilityHidden(true)
                }
                Button(action: updater.install) {
                    UpdateMark(phase: updater.phase)
                        .frame(width: DesktopStyle.iconSize, height: DesktopStyle.iconSize)
                        .contentShape(Rectangle())
                        .modifier(DesktopActionAppearance(
                            highlightColor: updater.failure == nil ? .accentColor : DesktopStyle.destructive,
                            idleColor: updater.failure == nil ? .accentColor.opacity(0.85) : DesktopStyle.destructive))
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!updater.isWorking)
                .help(help)
                .accessibilityLabel(updater.phase == .available ? "Install update \(updater.updateLabel)" : "Update")
                .accessibilityValue(updater.phase == .available ? "" : updater.status)
                .accessibilityHint(updater.phase == .available ? help : "")
            }
            .transition(.opacity)
            .task(id: notice) {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { showsNotice = notice != nil }
                guard let notice else { return }
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
                    .announcement: notice, .priority: NSAccessibilityPriorityLevel.medium.rawValue
                ])
                guard updater.failure != nil else { return }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.3)) { showsNotice = false }
            }
        }
    }
}

/// A circled arrow drawn to match the sidebar toggle. The circle doubles
/// as the progress ring.
private struct UpdateMark: View {
    let phase: AppUpdater.Phase
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var stroke: StrokeStyle {
        StrokeStyle(lineWidth: contrast == .increased ? 1.7 : 1.3, lineCap: .round, lineJoin: .round)
    }

    var body: some View {
        ZStack {
            switch phase {
            case .downloading(let progress?):
                Circle().stroke(style: stroke).opacity(0.22)
                ring(progress)
                arrow
            case .downloading(nil), .checking, .preparing, .relaunching:
                Circle().stroke(style: stroke).opacity(0.22)
                if reduceMotion {
                    ring(0.75)
                } else {
                    TimelineView(.animation) { context in
                        let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                        ring(0.28).rotationEffect(.degrees(turn * 360))
                    }
                }
                arrow
            case .waitingForReading:
                Circle().stroke(style: stroke)
                Path { path in
                    for x in [6.0, 10.0] {
                        path.move(to: CGPoint(x: x, y: 5.5))
                        path.addLine(to: CGPoint(x: x, y: 10.5))
                    }
                }
                .stroke(style: stroke)
            case .failed:
                Circle().stroke(style: stroke)
                Path { path in
                    path.move(to: CGPoint(x: 8, y: 4.5))
                    path.addLine(to: CGPoint(x: 8, y: 8.6))
                    path.move(to: CGPoint(x: 8, y: 11.4))
                    path.addLine(to: CGPoint(x: 8, y: 11.5))
                }
                .stroke(style: stroke)
            case .unavailable, .idle, .upToDate, .available:
                Circle().stroke(style: stroke)
                arrow
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    private func ring(_ progress: Double) -> some View {
        Circle()
            .trim(from: 0, to: max(0.04, progress))
            .stroke(style: stroke)
            .rotationEffect(.degrees(-90))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: progress)
    }

    private var arrow: some View {
        Path { path in
            path.move(to: CGPoint(x: 8, y: 4.4))
            path.addLine(to: CGPoint(x: 8, y: 11.4))
            path.move(to: CGPoint(x: 5, y: 8.5))
            path.addLine(to: CGPoint(x: 8, y: 11.5))
            path.addLine(to: CGPoint(x: 11, y: 8.5))
        }
        .stroke(style: stroke)
    }
}

/// The Updates section of Settings.
struct UpdateSettings: View {
    let updater: AppUpdater

    private var automatic: Binding<Bool> {
        Binding(get: { updater.automaticallyChecks }, set: { updater.setAutomaticallyChecks($0) })
    }

    var body: some View {
        SettingsGroup(title: "Updates") {
            if updater.isAvailable {
                SettingsRow {
                    SettingsSwitchLabel(title: "Check automatically", isOn: automatic)
                } controls: {
                    Toggle("Check for updates automatically", isOn: automatic)
                        .labelsHidden()
                }
                SettingsDivider()
            }
            versionRow(updater.summary)
        }
    }

    private func versionRow(_ summary: UpdateSummary) -> some View {
        Group {
            if let status = summary.status {
                ViewThatFits(in: .horizontal) {
                    SettingsRow {
                        version
                    } controls: {
                        statusView(status, summary).fixedSize()
                        action(summary)
                    }
                    stacked(summary) { statusView(status, summary).font(.callout).padding(.vertical, 2) }
                }
            } else {
                stacked(summary) {
                    if let detail = summary.detail { SettingsNote(text: detail, warning: summary.failed) }
                }
            }
        }
        .contentShape(Rectangle())
        .contextMenu { Button("Copy Version", action: copyVersion) }
    }

    private func stacked(_ summary: UpdateSummary, @ViewBuilder below: () -> some View) -> some View {
        let below = below()
        return SettingsRow {
            version
            below
        } controls: {
            action(summary)
        }
    }

    private var version: some View {
        let configuration = updater.configuration
        return Text(configuration.shortVersion)
            .monospacedDigit()
            .help(configuration.versionDetail)
            .accessibilityLabel(configuration.versionDetail)
            .accessibilityAction(named: "Copy Version", copyVersion)
    }

    private func copyVersion() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(updater.configuration.versionLabel, forType: .string)
    }

    private func action(_ summary: UpdateSummary) -> some View {
        Button(summary.action) {
            if updater.update != nil { updater.install() } else { updater.checkForUpdates() }
        }
        .buttonStyle(SettingsButton(kind: summary.prominent ? .prominent : .plain))
        .fixedSize()
        .disabled(!updater.isAvailable || updater.isWorking)
        .help(summary.actionHelp)
        .accessibilityLabel(summary.actionLabel)
    }

    private func statusView(_ text: String, _ summary: UpdateSummary) -> some View {
        HStack(spacing: 5) {
            switch summary.mark {
            case .none: EmptyView()
            case .done:
                Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
            case .working:
                ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 14, height: 14)
            case .progress(let value):
                ZStack {
                    Circle().stroke(lineWidth: 1.5).opacity(0.25)
                    Circle().trim(from: 0, to: max(0.04, value))
                        .stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 11, height: 11)
            case .paused:
                Image(systemName: "pause.fill").font(.system(size: 9))
            }
            Text(text).monospacedDigit()
        }
        .foregroundStyle(.secondary)
        .help(updater.status)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(updater.status)
    }
}
