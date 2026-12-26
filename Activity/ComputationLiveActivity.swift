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
            ActivityContent(state: context.state, stale: context.isStale)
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
                    JobStrip(jobs: state.jobs)
                        .padding(.top, 6)
                }
            } compactLeading: {
                CompactLeading(job: lead)
                    .id(lead?.id)
                    .transition(.opacity)
            } compactTrailing: {
                CompactTrailing(job: lead, second: state.secondJob)
                    .id(lead?.id)
                    .transition(.push(from: .bottom))
            } minimal: {
                IslandToken(job: lead)
                    .frame(width: 26, height: 26)
            }
            .keylineTint(lead?.ink ?? Palette.accent)
        }
        // CarPlay (and the Apple Watch's Smart Stack) show the small family; without it they fall back to the
        // island's compact views, one ring and one label.
        .supplementalActivityFamilies([.small, .medium])
    }
}

/// The Lock Screen (medium) or, in CarPlay and on the watch, the same panel made small.
struct ActivityContent: View {
    let state: ComputationAttributes.ContentState
    let stale: Bool
    @Environment(\.activityFamily) private var family

    var body: some View {
        switch family {
        case .small: SmallPanel(state: state, stale: stale)
        default: LockScreenView(state: state, stale: stale)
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

// ------------------------------------------------------------------ CarPlay
// The small family: CarPlay's dashboard tile (about 2.5 : 1) and the watch's Smart Stack. Not interactive, glanced
// at while driving: the header line, then up to three rings in the jobs' colours, each with its short title under
// it. A batch's ring is cut into its runs with "5/8" inside; a job's ring has its percent. No dot grids or ETAs:
// too small to read at a glance.

struct SmallPanel: View {
    let state: ComputationAttributes.ContentState
    let stale: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "cpu").foregroundStyle(Palette.accent)
                Text(stale ? "no news from the PC" : state.summary)
                    .foregroundStyle(stale ? Palette.warn : .secondary)
                    .lineLimit(1)
            }
            .font(.caption2.weight(.semibold))
            if state.jobs.isEmpty {
                Text("Nothing running").font(.caption2).foregroundStyle(.secondary)
            } else {
                ViewThatFits(in: .horizontal) {
                    ForEach(Array(stride(from: min(3, state.jobs.count), through: 1, by: -1)), id: \.self) { count in
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(Array(state.jobs.prefix(count))) { SmallGauge(job: $0) }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SmallGauge: View {
    let job: Job

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                if job.segments > 0 {
                    SegmentRing(segments: job.segments, done: job.doneRuns, colour: job.ink, lineWidth: 4)
                } else {
                    RingGauge(fraction: job.ringFraction, colour: job.ink, lineWidth: 4)
                }
                centre.font(.system(size: 11, weight: .semibold).monospacedDigit()).minimumScaleFactor(0.7)
            }
            .frame(width: 40, height: 40)
            Text(job.label).font(.caption2.weight(.semibold)).foregroundStyle(job.ink).lineLimit(1)
        }
        .frame(width: 58)
    }

    @ViewBuilder private var centre: some View {
        switch job.state {
        case "done": Image(systemName: "checkmark")
        case "failed", "lost": Image(systemName: "exclamationmark")
        case "paused": Image(systemName: job.pauseSymbol)
        default:
            if job.segments > 0 {
                Text("\(job.doneRuns)/\(job.segments)").contentTransition(.numericText(value: Double(job.doneRuns)))
            } else if let fraction = job.fraction {
                Text("\(Int((fraction * 100).rounded()))%").contentTransition(.numericText(value: fraction))
            } else {
                Image(systemName: "ellipsis")
            }
        }
    }
}

// ------------------------------------------------------------------ narrow island
// Where the island is narrow (the iPhone Duo's side bar, an iPhone in landscape, two activities on an iPhone 18 Pro),
// the compact views at a reduced width (isDynamicIslandLimitedInWidth, iOS 27). In the Duo's vertical side bar the
// pill keeps a slot for each: leading on top, trailing under it (seen on the phone: with the trailing view empty the
// lower half of the pill stayed blank). So the top slot is the lead job's token (its ring in its colour, the figure
// inside), and the lower one is the next current job's token, or, with only one job, its time left ("12:34").

struct CompactLeading: View {
    let job: Job?

    var body: some View {
        if #available(iOS 27.0, *) {
            LimitedAware(job: job, second: nil, leading: true)
        } else {
            IslandRing(job: job, lineWidth: 3.5).frame(width: 22, height: 22)
        }
    }
}

struct CompactTrailing: View {
    let job: Job?
    let second: Job?

    var body: some View {
        if #available(iOS 27.0, *) {
            LimitedAware(job: job, second: second, leading: false)
        } else {
            IslandLabel(job: job)
        }
    }
}

@available(iOS 27.0, *)
private struct LimitedAware: View {
    let job: Job?
    let second: Job?
    let leading: Bool
    @Environment(\.isDynamicIslandLimitedInWidth) private var limited

    var body: some View {
        if limited {
            if leading {
                IslandToken(job: job).frame(width: 26, height: 26)
            } else if let second {
                IslandToken(job: second).frame(width: 26, height: 26)
            } else if let job, job.hasEta {
                EtaText(job: job)
                    .font(.system(size: 9, weight: .semibold, design: .rounded))
                    .foregroundStyle(job.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(width: 26)
            } else {
                EmptyView()
            }
        } else if leading {
            IslandRing(job: job, lineWidth: 3.5).frame(width: 22, height: 22)
        } else {
            IslandLabel(job: job)
        }
    }
}

/// The lead job as one small token: its ring (cut into runs for a batch) with the figure inside: runs done for a
/// batch ("5"), the percent for a job ("42"), a check when done, "!" when it failed.
struct IslandToken: View {
    let job: Job?

    var body: some View {
        ZStack {
            IslandRing(job: job, lineWidth: 3)
            if let job { centre(job).foregroundStyle(.white) }
        }
    }

    @ViewBuilder private func centre(_ job: Job) -> some View {
        switch job.state {
        case "done": Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy))
        case "failed", "lost": Text("!").font(.system(size: 11, weight: .heavy, design: .rounded))
        case "paused": Image(systemName: job.pauseSymbol).font(.system(size: 9, weight: .heavy))
        default:
            if job.segments > 0 {
                number(job.doneRuns, value: Double(job.doneRuns))
            } else if let fraction = job.fraction {
                number(min(99, Int((fraction * 100).rounded(.down))), value: fraction)
            }
        }
    }

    private func number(_ n: Int, value: Double) -> some View {
        Text("\(n)")
            .font(.system(size: n >= 10 ? 9.5 : 11, weight: .bold, design: .rounded).monospacedDigit())
            .minimumScaleFactor(0.7)
            .contentTransition(.numericText(value: value))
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
        case "paused": return job.pauseWord ?? "paused"
        default:
            if job.segments > 0 { return "\(job.doneRuns)/\(job.segments)" }
            if let fraction = job.fraction { return "\(Int((fraction * 100).rounded()))%" }
            return ""
        }
    }
}
