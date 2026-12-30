import SwiftUI

struct RecordingsView: View {
    let archive: LearningArchive
    let search: String

    var body: some View {
        let key = LearningArchive.key(search)
        let rows = archive.recordings.filter { $0.matches(key) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                RecordingProgress(progress: archive.progress)
                    .padding(.vertical, 18)
                Divider()
                if archive.recordings.isEmpty {
                    ContentUnavailableView("No saved recordings", systemImage: "film",
                        description: Text("After a hold, choose Save as correct or edit the phrase and choose Save & Learn."))
                        .frame(minHeight: 180)
                } else if rows.isEmpty {
                    ContentUnavailableView.search(text: search).frame(minHeight: 180)
                } else {
                    ForEach(rows) { row in
                        RecordingRow(row: row)
                        if row.id != rows.last?.id { Divider() }
                    }
                }
            }.padding(.horizontal, 22)
        }
    }
}

private struct RecordingProgress: View {
    let progress: LearningArchive.Progress

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 18) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(clock(progress.silentFrames))
                        .font(.system(size: 30, weight: .semibold, design: .rounded))
                    Text("Silent mode").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                metric(progress.confirmed, "Confirmed")
                metric(progress.corrected, "Corrected")
                if progress.sessions > 0 {
                    metric(progress.sessions, progress.sessions == 1 ? "Session" : "Sessions")
                        .help("Distinct sessions with a saved session ID.")
                }
            }.monospacedDigit()
            VStack(spacing: 7) {
                // The two segments share one time scale, with a break at five minutes.
                GeometryReader { proxy in
                    let third = max(0, proxy.size.width - 4) / 3
                    HStack(spacing: 4) {
                        segment(start: 0, seconds: 300).frame(width: third)
                        segment(start: 300, seconds: 600).frame(width: third * 2)
                    }
                }
                .frame(height: 6)
                .accessibilityHidden(true)
                HStack {
                    if let goal = progress.nextGoalMinutes {
                        Text("\(clock(goal * 60 * 25 - progress.silentFrames, roundUp: true)) to \(goal) min")
                    } else {
                        Label("Both goals reached", systemImage: "checkmark")
                    }
                    Spacer()
                    milestone(5)
                    milestone(15)
                }
                .font(.callout).monospacedDigit()
            }
            Text(exclusions).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func metric(_ count: Int, _ label: String) -> some View {
        VStack(alignment: .trailing, spacing: 3) {
            Text(count.formatted()).font(.title2.weight(.medium))
            Text(label).foregroundStyle(.secondary)
        }
    }

    private func segment(start: Double, seconds: Double) -> some View {
        let fraction = min(1, max(0, (progress.silentSeconds - start) / seconds))
        return GeometryReader { proxy in
            Capsule().fill(.primary.opacity(0.1))
                .overlay(alignment: .leading) {
                    Capsule().fill(.primary).frame(width: proxy.size.width * fraction)
                }
        }
    }

    private func milestone(_ minutes: Int) -> some View {
        let done = progress.silentFrames >= minutes * 60 * 25
        return Label("\(minutes) min", systemImage: done ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(done ? .primary : .secondary)
            .accessibilityValue(done ? "Reached" : "In progress")
    }

    private var exclusions: String {
        var notes = [String]()
        if progress.calibrationFrames > 0 {
            notes.append("\(clock(progress.calibrationFrames)) calibration (\(clock(progress.validationFrames)) held out)")
        }
        if progress.otherFrames > 0 {
            notes.append("\(clock(progress.otherFrames)) without a silent-mode label")
        }
        return notes.isEmpty ? "Both goals count saved clips in silent mode." :
            "Outside the goals  ·  " + notes.joined(separator: "  ·  ")
    }

    private func clock(_ frames: Int, roundUp: Bool = false) -> String {
        let seconds = (frames + (roundUp ? 24 : 0)) / 25
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

private struct RecordingRow: View {
    let row: LearningArchive.Recording

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: row.confirmed ? "checkmark.circle" : "pencil")
                .foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(row.phrase).font(.system(size: 15, weight: .medium))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if !row.confirmed && row.original != row.phrase {
                    Text("From “" + row.original + "”").font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Text(row.confirmed ? "Confirmed" : "Corrected")
                    if row.pending { Text("Queued") }
                    if let date = row.createdAt {
                        Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }
                }.font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Text(row.seconds.formatted(.number.precision(.fractionLength(1...2))) + " s")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }.padding(.vertical, 14)
    }
}
