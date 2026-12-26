import SwiftUI

/// Colours, gauges, batch blocks and job rows, drawn the same in the Live Activity and in the app.
enum Palette {
    static let accent = Color(red: 0.36, green: 0.78, blue: 0.96)   // DeskWidget's ACCENT
    static let ok = Color(red: 0.19, green: 0.82, blue: 0.35)
    static let warn = Color(red: 1.0, green: 0.62, blue: 0.04)
    static let err = Color(red: 1.0, green: 0.27, blue: 0.23)
    static let track = Color.white.opacity(0.18)

    /// One colour per current job (the relay hands out `colour` so no two share one).
    static let tasks: [Color] = [
        Color(red: 0.35, green: 0.78, blue: 0.98),   // cyan
        Color(red: 0.75, green: 0.35, blue: 0.95),   // violet
        Color(red: 1.00, green: 0.62, blue: 0.04),   // orange
        Color(red: 1.00, green: 0.22, blue: 0.37),   // pink
        Color(red: 0.19, green: 0.82, blue: 0.35),   // green
        Color(red: 1.00, green: 0.84, blue: 0.04),   // yellow
    ]

    static func task(_ index: Int?) -> Color {
        guard let index, index >= 0 else { return accent }
        return tasks[index % tasks.count]
    }
}

extension Job {
    /// The colour its gauge or dots are drawn in: its own, red when it failed or stopped.
    var ink: Color {
        if state == "failed" || state == "lost" { return Palette.err }
        return isPaused ? tint.opacity(0.45) : tint
    }

    /// 0...1 for a ring: finished runs of a batch, else the fraction.
    var ringFraction: Double {
        if state == "done" { return 1 }
        if segments > 0 { return min(1, (current ?? 0) / Double(segments)) }
        return fraction ?? 0
    }

    var doneRuns: Int { state == "done" ? segments : Int(min(Double(segments), max(0, current ?? 0))) }

    var hasEta: Bool { isActive && !isPaused && (eta.map { $0 > Date() } ?? false) }

    /// "review", "paused", "pausing…" or nil.
    var pauseWord: String? { wantsReview ? "review" : (isPaused ? "paused" : (isPausing ? "pausing…" : nil)) }
    /// In a paused job's ring: an eye when it waits for the user's verdict.
    var pauseSymbol: String { wantsReview ? "eye.fill" : "pause.fill" }
}

/// Time left until the ETA, counting down by itself between pushes ("38:12").
struct EtaText: View {
    let job: Job

    var body: some View {
        if let eta = job.eta, job.hasEta {
            Text(timerInterval: min(Date(), eta)...eta, countsDown: true)   // min: the ETA may pass just now
                .monospacedDigit()
                .multilineTextAlignment(.center)
        }
    }
}

/// A smooth ring gauge.
struct RingGauge: View {
    let fraction: Double
    let colour: Color
    var lineWidth: CGFloat = 5

    var body: some View {
        ZStack {
            Circle().stroke(Palette.track, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: max(0.001, min(1, fraction)))
                .stroke(colour, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
    }
}

/// A ring cut into one arc per run: finished runs in the batch's colour, the run in progress white,
/// the rest dim. More runs than `maxArcs` would be too thin: a smooth ring instead.
struct SegmentRing: View {
    let segments: Int
    let done: Int
    let colour: Color
    var lineWidth: CGFloat = 3.5
    var maxArcs = 16

    var body: some View {
        if segments > maxArcs || segments < 1 {
            RingGauge(fraction: segments > 0 ? Double(done) / Double(segments) : 0, colour: colour,
                      lineWidth: lineWidth)
        } else {
            let gap = segments > 12 ? 0.018 : 0.026   // of a turn
            ZStack {
                ForEach(0..<segments, id: \.self) { index in
                    let from = Double(index) / Double(segments) + gap / 2
                    let to = Double(index + 1) / Double(segments) - gap / 2
                    Circle()
                        .trim(from: from, to: max(from, to))
                        .stroke(index < done ? colour : (index == done ? Color.white : Palette.track),
                                style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                        .rotationEffect(.degrees(-90))
                }
            }
            .padding(lineWidth / 2)
        }
    }
}

/// One dot per run, in rows.
struct DotGrid: View {
    let segments: Int
    let done: Int
    let colour: Color
    let width: CGFloat

    var body: some View {
        let columns = segments <= 8 ? 4 : (segments <= 18 ? 6 : (segments <= 40 ? 8 : 10))
        let gap: CGFloat = columns <= 4 ? 5 : (columns <= 6 ? 4 : 3)
        let size = (width - gap * CGFloat(columns - 1)) / CGFloat(columns)
        let rows = (segments + columns - 1) / columns
        VStack(alignment: .leading, spacing: gap) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: gap) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        if index < segments {
                            Circle()
                                .fill(index < done ? colour : (index == done ? Color.white : Palette.track))
                                .frame(width: size, height: size)
                        }
                    }
                }
            }
        }
    }
}

/// A batch on the Lock Screen: its short title, a dot per run, "5/8" and the ETA.
struct BatchBlock: View {
    let job: Job
    static let width: CGFloat = 84

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(job.label).font(.caption2.weight(.semibold)).foregroundStyle(job.ink).lineLimit(1)
            DotGrid(segments: job.segments, done: job.doneRuns, colour: job.ink, width: BatchBlock.width - 16)
            HStack(spacing: 4) {
                Text(job.state == "done" ? "done" : "\(job.doneRuns)/\(job.segments)")
                    .contentTransition(.numericText(value: Double(job.doneRuns)))
                Spacer(minLength: 0)
                if let word = job.pauseWord { Text(word) } else { EtaText(job: job) }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(8)
        .frame(width: BatchBlock.width, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A single job on the Lock Screen: a ring with the percent inside, its short title, the ETA.
struct JobGauge: View {
    let job: Job
    static let width: CGFloat = 62

    var body: some View {
        VStack(spacing: 3) {
            ZStack {
                RingGauge(fraction: job.ringFraction, colour: job.ink, lineWidth: 5)
                centre.font(.caption2.weight(.semibold)).foregroundStyle(.white)
            }
            .frame(width: 48, height: 48)
            Text(job.label).font(.caption2.weight(.semibold)).foregroundStyle(job.ink).lineLimit(1)
            Group {
                if let word = job.pauseWord {
                    Text(word)
                } else if job.hasEta {
                    EtaText(job: job)
                } else {
                    Text(caption)
                }
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(job.state == "quiet" ? Palette.warn : .secondary)
            .lineLimit(1)
        }
        .frame(width: JobGauge.width)
    }

    @ViewBuilder private var centre: some View {
        switch job.state {
        case "done": Image(systemName: "checkmark")
        case "failed", "lost": Image(systemName: "exclamationmark")
        case "paused": Image(systemName: job.pauseSymbol)
        default:
            if let fraction = job.fraction {
                Text("\(Int((fraction * 100).rounded()))%")
                    .contentTransition(.numericText(value: fraction))
            } else {
                Image(systemName: "ellipsis")
            }
        }
    }

    private var caption: String {
        switch job.state {
        case "done": return "done"
        case "failed": return "failed"
        case "lost": return "stopped"
        case "quiet": return "no news"
        case "paused": return "paused"
        default: return job.host.isEmpty ? "" : job.host
        }
    }
}

/// Batches pinned first, then gauges: as many as fit the width. The width isn't fixed: a flat iPhone's Lock Screen
/// fits about four, the iPhone Duo's inner screen more (ViewThatFits takes the longest row that fits).
struct JobStrip: View {
    let jobs: [Job]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: jobs.count, through: 1, by: -1)), id: \.self) { count in
                row(Array(jobs.prefix(count)))
            }
        }
    }

    private func row(_ shown: [Job]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(shown) { job in
                if job.segments > 0 && (job.isActive || job.state == "done") {
                    BatchBlock(job: job)
                } else {
                    JobGauge(job: job)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The app's list row: title, host, the figure, a bar or a dot row, and time left.
struct JobLine: View {
    let job: Job

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                if job.segments > 0 {
                    SegmentRing(segments: job.segments, done: job.doneRuns, colour: job.ink, lineWidth: 4)
                } else {
                    RingGauge(fraction: job.ringFraction, colour: job.ink, lineWidth: 4)
                }
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(job.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if !job.host.isEmpty {
                        Text(job.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(job.figure)
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(job.ink)
                }
                detail.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if job.wantsReview, let sheets = job.review {
            Text(sheets == 1 ? "waiting for your review" : "\(sheets) sheets waiting for your review").foregroundStyle(Palette.warn)
        } else if job.isPaused {
            Text("paused · Continue goes on from here")
        } else if job.isPausing {
            Text("pausing… it stops at its next report")
        } else if let eta = job.eta, job.hasEta {
            HStack(spacing: 3) {
                EtaText(job: job)
                Text("left · done at")
                Text(eta, style: .time)
            }
        } else if job.state == "quiet" {
            Text("no update for a while")
        } else if let ended = job.ended, !job.isActive {
            Text(job.state == "done" ? "finished " : "ended ") + Text(ended, style: .time)
        } else if !job.message.isEmpty {
            Text(job.message)
        } else {
            Text("started ") + Text(job.started, style: .time)
        }
    }
}
