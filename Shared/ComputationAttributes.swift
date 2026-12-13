import ActivityKit
import Foundation

/// The Live Activity's data. The relay sends `ContentState` as JSON in every push (docs/PROTOCOL.md),
/// so names and shapes here must stay as they are there. Times are epoch seconds (Double).
struct ComputationAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var jobs: [Job]          // at most 3: running ones (oldest first), then the newest finished
        var running: Int
        var queued: Int
        var updatedAt: Double
    }

    var title: String
}

struct Job: Codable, Hashable, Identifiable {
    var id: String
    var title: String
    var host: String
    var state: String            // running | quiet | queued | done | failed | lost
    var fraction: Double?
    var current: Double?
    var total: Double?
    var unit: String
    var batch: Bool
    var etaAt: Double?
    var startedAt: Double
    var endedAt: Double?
    var message: String

    var isActive: Bool { state == "running" || state == "quiet" }
    var eta: Date? { etaAt.map { Date(timeIntervalSince1970: $0) } }
    var started: Date { Date(timeIntervalSince1970: startedAt) }
    var ended: Date? { endedAt.map { Date(timeIntervalSince1970: $0) } }

    /// Number of small bars for a batch (one per run), 0 for an ordinary bar.
    var segments: Int {
        guard batch, let total, total >= 1, total <= 60 else { return 0 }
        return Int(total)
    }

    /// What goes where a percent would: "42%", "6/8 runs", "done", "failed", "stopped".
    var figure: String {
        switch state {
        case "done": return "done"
        case "failed": return "failed"
        case "lost": return "stopped"
        case "queued": return "queued"
        default: break
        }
        if segments > 0 {
            return "\(Job.count(current ?? 0))/\(segments)" + (unit.isEmpty ? "" : " \(unit)")
        }
        if let fraction { return "\(Int((fraction * 100).rounded()))%" }
        if let current { return Job.count(current) + (unit.isEmpty ? "" : " \(unit)") }
        return ""
    }

    static func count(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.3g", value)
    }
}

extension ComputationAttributes.ContentState {
    /// "2 running · 3 queued"
    var summary: String {
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if queued > 0 { parts.append("\(queued) queued") }
        if parts.isEmpty { parts.append(jobs.isEmpty ? "idle" : "finished") }
        return parts.joined(separator: " · ")
    }

    /// The job the Dynamic Island shows: the active one closest to finishing, else the first.
    var lead: Job? {
        let active = jobs.filter(\.isActive)
        return active.min { ($0.etaAt ?? .infinity) < ($1.etaAt ?? .infinity) } ?? jobs.first
    }
}
