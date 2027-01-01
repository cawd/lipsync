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
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: DesktopStyle.actionSpacing) {
                Text("Updates")
                    .font(DesktopStyle.fieldLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if updater.phase == .checking {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                }
                action
                    .buttonStyle(.plain)
                    .fixedSize()
                    .modifier(DesktopActionAppearance(highlighted: updater.phase == .available,
                                                      highlightColor: updater.update == nil ? nil : .accentColor))
                    .disabled(!updater.isAvailable || updater.isWorking)
            }
            .frame(minHeight: DesktopStyle.iconSize)

            VStack(alignment: .leading, spacing: 3) {
                Text(updater.configuration.versionLabel)
                    .textSelection(.enabled)
                status
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if updater.isAvailable {
                HStack(spacing: DesktopStyle.actionSpacing) {
                    Text("Check automatically")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { automatic.wrappedValue.toggle() }
                        .accessibilityHidden(true)
                    Toggle("Check for updates automatically", isOn: automatic)
                        .labelsHidden()
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder private var action: some View {
        if updater.update != nil {
            Button(updater.failure == nil ? updater.installTitle : "Try Again", action: updater.install)
        } else {
            Button("Check for Updates", action: updater.checkForUpdates)
        }
    }

    @ViewBuilder private var status: some View {
        switch updater.phase {
        case .failed: Label(updater.status, systemImage: "exclamationmark.triangle")
        case .upToDate(nil): Label(updater.status, systemImage: "checkmark")
        default: Text(updater.status)
        }
    }
}
