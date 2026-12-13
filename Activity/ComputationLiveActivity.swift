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
/// ends it by push (docs/PROTOCOL.md); nothing here asks the network. iOS animates only between
/// pushes: rings and dots change, numbers roll, and the island's job slides to the next.
struct ComputationLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ComputationAttributes.self) { context in
            LockScreenView(state: context.state, stale: context.isStale)
                .activityBackgroundTint(Color.black.opacity(0.78))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state
            let lead = state.leadJob
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Computation", systemImage: "cpu")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Palette.accent)
                        .padding(.leading, 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(state.summary).font(.caption).foregroundStyle(.secondary).padding(.trailing, 6)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    JobStrip(jobs: state.jobs, width: 320)
                        .padding(.top, 6)
                }
            } compactLeading: {
                IslandRing(job: lead, lineWidth: 3.5)
                    .frame(width: 22, height: 22)
                    .id(lead?.id)
                    .transition(.opacity)
            } compactTrailing: {
                IslandLabel(job: lead)
                    .id(lead?.id)
                    .transition(.push(from: .bottom))
            } minimal: {
                IslandRing(job: lead, lineWidth: 3.5)
                    .frame(width: 24, height: 24)
            }
            .keylineTint(lead?.ink ?? Palette.accent)
        }
    }
}

struct LockScreenView: View {
    let state: ComputationAttributes.ContentState
    let stale: Bool

    var body: some View {
        // iOS gives a Lock Screen activity at most ~160 pt: one header and one row of blocks and gauges.
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").foregroundStyle(Palette.accent)
                Text("Computation").font(.caption.weight(.semibold))
                Spacer()
                Text(stale ? "no news from the PC" : state.summary)
                    .font(.caption)
                    .foregroundStyle(stale ? Palette.warn : .secondary)
            }
            if state.jobs.isEmpty {
                Text("Nothing running").font(.caption).foregroundStyle(.secondary)
            } else {
                JobStrip(jobs: state.jobs)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// The island's gauge: a batch's ring cut into one arc per run; a single job's smooth ring
/// (single jobs lead only while no batch runs: the relay picks `lead`).
struct IslandRing: View {
    let job: Job?
    var lineWidth: CGFloat

    var body: some View {
        if let job {
            if job.segments > 0 {
                SegmentRing(segments: job.segments, done: job.doneRuns, colour: job.ink, lineWidth: lineWidth)
            } else {
                RingGauge(fraction: job.ringFraction, colour: job.ink, lineWidth: lineWidth)
            }
        } else {
            Image(systemName: "cpu").foregroundStyle(Palette.accent)
        }
    }
}

/// The island's text: the short title in the job's colour, then "5/8" or "42%".
struct IslandLabel: View {
    let job: Job?

    var body: some View {
        if let job {
            HStack(spacing: 4) {
                Text(job.label).foregroundStyle(job.ink).lineLimit(1)
                Text(figure(job))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: job.ringFraction))
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: 120, alignment: .trailing)
        }
    }

    private func figure(_ job: Job) -> String {
        switch job.state {
        case "done": return "✓"
        case "failed": return "!"
        case "lost": return "!"
        default:
            if job.segments > 0 { return "\(job.doneRuns)/\(job.segments)" }
            if let fraction = job.fraction { return "\(Int((fraction * 100).rounded()))%" }
            return ""
        }
    }
}
