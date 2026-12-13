import SwiftUI

/// Colours and job rows, drawn the same in the Live Activity and in the app.
enum Palette {
    static let accent = Color(red: 0.36, green: 0.78, blue: 0.96)   // DeskWidget's ACCENT
    static let ok = Color(red: 0.42, green: 0.85, blue: 0.52)
    static let warn = Color(red: 0.98, green: 0.73, blue: 0.29)
    static let err = Color(red: 0.96, green: 0.43, blue: 0.43)
    static let track = Color.white.opacity(0.16)

    static func colour(_ state: String) -> Color {
        switch state {
        case "done": return ok
        case "failed", "lost": return err
        case "quiet": return warn
        case "queued": return .gray
        default: return accent
        }
    }
}

/// One small bar per run of a batch, `current` of them filled.
struct SegmentBar: View {
    let segments: Int
    let filled: Int
    let colour: Color

    var body: some View {
        HStack(spacing: segments > 30 ? 1 : 2) {
            ForEach(0..<segments, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(index < filled ? colour : Palette.track)
            }
        }
        .frame(height: 6)
    }
}

/// An ordinary bar; an unknown fraction shows an empty track.
struct FractionBar: View {
    let fraction: Double?
    let colour: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.track)
                if let fraction {
                    Capsule().fill(colour).frame(width: max(4, geo.size.width * min(1, max(0, fraction))))
                }
            }
        }
        .frame(height: 6)
    }
}

struct JobBar: View {
    let job: Job

    var body: some View {
        let colour = Palette.colour(job.state)
        if job.segments > 0 {
            SegmentBar(segments: job.segments, filled: Int(job.current ?? 0), colour: colour)
        } else {
            FractionBar(fraction: job.state == "done" ? 1 : job.fraction, colour: colour)
        }
    }
}

/// Title, host, the figure, the bar, and time left (or when it ended).
struct JobLine: View {
    let job: Job
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(job.title)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(1)
                if !job.host.isEmpty {
                    Text(job.host).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                if compact, job.isActive, let eta = job.eta, eta > Date() {
                    // time left on the title line: the Lock Screen has room for little
                    Text(timerInterval: Date()...eta, countsDown: true)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 56, alignment: .trailing)
                }
                Text(job.figure)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Palette.colour(job.state))
            }
            JobBar(job: job)
            if !compact {
                detail.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if job.isActive, let eta = job.eta, eta > Date() {
            HStack(spacing: 3) {
                Text(timerInterval: Date()...eta, countsDown: true).monospacedDigit()
                Text("left")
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
