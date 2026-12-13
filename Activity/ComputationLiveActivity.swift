import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DeskWidgetActivityBundle: WidgetBundle {
    var body: some Widget {
        ComputationLiveActivity()
    }
}

/// The Live Activity: the Lock Screen banner and the Dynamic Island. The relay starts, updates and
/// ends it by push (docs/PROTOCOL.md); nothing here asks the network.
struct ComputationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ComputationAttributes.self) { context in
            LockScreenView(state: context.state, stale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.78))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let lead = state.lead
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Computation", systemImage: "cpu")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(state.summary).font(.caption).foregroundStyle(.secondary)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        ForEach(state.jobs.prefix(2)) { job in
                            JobLine(job: job, compact: true)
                        }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: "cpu").foregroundStyle(Palette.colour(lead?.state ?? "running"))
            } compactTrailing: {
                CompactFigure(job: lead)
            } minimal: {
                MinimalRing(job: lead)
            }
            .keylineTint(Palette.accent)
        }
    }
}

struct LockScreenView: View {
    let state: ComputationAttributes.ContentState
    let stale: Bool

    var body: some View {
        // iOS gives a Lock Screen activity at most ~160 pt; taller content is centred and clipped.
        // So: a header and at most two compact rows (title line + bar).
        let shown = Array(state.jobs.prefix(2))
        let more = max(0, state.running + (state.jobs.count - state.jobs.filter(\.isActive).count) - shown.count)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").foregroundStyle(Palette.accent)
                Text("Computation").font(.caption.weight(.semibold))
                Spacer()
                Text(stale ? "no news from the PC" : state.summary)
                    .font(.caption)
                    .foregroundStyle(stale ? Palette.warn : .secondary)
            }
            ForEach(shown) { job in
                JobLine(job: job, compact: true)
            }
            if state.jobs.isEmpty {
                Text("Nothing running").font(.caption).foregroundStyle(.secondary)
            } else if more > 0 {
                Text("+\(more) more").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// Compact trailing: time left if known, else the figure.
struct CompactFigure: View {
    let job: Job?

    var body: some View {
        if let job, job.isActive, let eta = job.eta, eta > Date() {
            Text(timerInterval: Date()...eta, countsDown: true)
                .monospacedDigit()
                .font(.caption2)
                .frame(maxWidth: 52)
        } else {
            Text(job?.figure ?? "")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Palette.colour(job?.state ?? "running"))
        }
    }
}

struct MinimalRing: View {
    let job: Job?

    var body: some View {
        let colour = Palette.colour(job?.state ?? "running")
        let fraction = job.flatMap { j -> Double? in
            if j.state == "done" { return 1 }
            if j.segments > 0 { return (j.current ?? 0) / Double(j.segments) }
            return j.fraction
        } ?? 0
        ZStack {
            Circle().stroke(Palette.track, lineWidth: 3)
            Circle().trim(from: 0, to: fraction)
                .stroke(colour, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(2)
    }
}
