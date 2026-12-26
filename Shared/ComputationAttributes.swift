import ActivityKit
import Foundation
import SwiftUI

/// The Live Activity's data. The relay sends `ContentState` as JSON in every push (docs/PROTOCOL.md),
/// so names and shapes here must stay as they are there. Times are epoch seconds (Double).
struct ComputationAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var jobs: [Job]          // at most 8: running batches first, then running jobs, then the newest finished
        var running: Int
        var queued: Int
        var updatedAt: Double
        var lead: Int? = nil     // index in `jobs` the Dynamic Island shows (a batch while one runs)
        var paused: Int? = nil   // jobs waiting at the user's request (not counted in `running`)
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
    var short: String? = nil     // label for small spaces, made by the relay ("F1-TB-4Hz")
    var colour: Int? = nil       // index into Palette.tasks; each current job has its own

    var label: String { (short?.isEmpty == false ? short : nil) ?? title }
    var tint: Color { Palette.task(colour) }
    var pausable: Bool? = nil    // it can pause: the app offers Pause / Continue
    var pauseAsked: Bool? = nil  // Pause was asked; it stops at its next report ("pausing…")
    var review: Int? = nil       // so many QC sheets wait for the user's verdict (the state is then "paused")

    /// Running, quiet or paused: not finished, not waiting its turn.
    var isActive: Bool { state == "running" || state == "quiet" || state == "paused" }
    var isPaused: Bool { state == "paused" }
    var wantsReview: Bool { isPaused && (review ?? 0) > 0 }
    var isPausing: Bool { pauseAsked == true && !isPaused }
    var canPause: Bool { pausable == true && isActive }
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
        String(format: value.rounded() == value ? "%.0f" : "%.3g", value)   // Int(value) would crash on a huge one
    }
}

extension ComputationAttributes.ContentState {
    /// "1 to review · 2 running · 3 queued"
    var summary: String {
        var parts: [String] = []
        let reviews = jobs.filter(\.wantsReview).count
        if reviews > 0 { parts.append("\(reviews) to review") }
        if running > 0 { parts.append("\(running) running") }
        if let paused, paused > reviews { parts.append("\(paused - reviews) paused") }
        if queued > 0 { parts.append("\(queued) queued") }
        if parts.isEmpty { parts.append(jobs.isEmpty ? "idle" : "finished") }
        return parts.joined(separator: " · ")
    }

    /// The job the Dynamic Island shows: the relay's pick, else a running batch, else the first.
    var leadJob: Job? {
        if let lead, jobs.indices.contains(lead) { return jobs[lead] }
        return jobs.first { $0.isActive && $0.segments > 0 } ?? jobs.first(where: \.isActive) ?? jobs.first
    }

    /// The next current job after the lead, for the narrow island's second slot.
    var secondJob: Job? {
        let lead = leadJob
        return jobs.first { $0.isActive && $0.id != lead?.id }
    }
}
