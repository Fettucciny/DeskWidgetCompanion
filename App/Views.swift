import ActivityKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var paired = Relay.shared.isPaired
    @Published var response: JobsResponse?
    @Published var error: String?
    @Published var loading = false
    @Published var hasActivity = false
    @Published var tab = AppTab.jobs   // here, so a fold or unfold keeps it
    @Published var asking: Set<String> = []   // jobs whose Pause / Continue or Review is on its way
    @Published var review: OpenReview?

    init() {
        NotificationCenter.default.addObserver(forName: Relay.unpairedNotice, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.paired = false
                self?.response = nil
                Tokens.shared.endActivities()
            }
        }
    }

    func refresh(quietly: Bool = false) async {
        guard paired else { return }
        loading = !quietly
        defer { loading = false }
        do {
            response = try await Relay.shared.jobs()
            error = nil
        } catch {
            if Task.isCancelled { return }   // the tab was left: no error
            self.error = error.localizedDescription
        }
        hasActivity = Tokens.shared.hasActivity
    }

    func didPair() async {
        paired = true
        await Tokens.shared.enableNotifications()
        await Tokens.shared.sendAll()
        await refresh()
    }

    /// Pause or continue a job: the relay passes it to DeskWidget, and the list shows "pausing…" once
    /// DeskWidget has it (about a second), "paused" once the job stopped at its next report.
    func setPaused(_ job: Job, _ pause: Bool) async {
        asking.insert(job.id)
        defer { asking.remove(job.id) }
        do {
            try await Relay.shared.pause(job.id, pause)
            error = nil
            try? await Task.sleep(for: .seconds(1.5))
            await refresh()
        } catch {
            self.error = "Couldn't \(pause ? "pause" : "continue") it: \(error.localizedDescription)"
        }
    }

    func openReview(_ job: Job) async {
        asking.insert(job.id)
        defer { asking.remove(job.id) }
        do {
            review = OpenReview(title: job.title, url: try await Relay.shared.reviewURL(job.id))
            error = nil
        } catch {
            self.error = "Couldn't open the review: \(error.localizedDescription)"
        }
    }

    func showActivity() {
        guard let state = response?.state else { return }
        do {
            try Tokens.shared.showActivity(state)
            hasActivity = true
        } catch {
            self.error = "Couldn't show it: \(error.localizedDescription)"
        }
    }
}

struct RootView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if model.paired {
                MainTabs(model: model)
            } else {
                NavigationStack { PairView(model: model) }
            }
        }
        .task {
            if model.paired { await Tokens.shared.sendAll() }
        }
        .onChange(of: phase) { _, phase in
            guard phase == .active else { return }
            // started in the background before the first unlock, the app couldn't read its pairing yet
            model.paired = Relay.shared.isPaired
            guard model.paired else { return }
            Task {
                await Tokens.shared.sendAll()
                await model.refresh()
            }
        }
    }
}

enum AppTab: Hashable { case jobs, claude, settings }

/// The tabs: one standard TabView on every screen (docs/DESIGN-IPHONE-DUO.md). On the iPhone Duo's inner screen the
/// system moves the tabs and every toolbar button into the bar on the right edge, below the camera; so every action
/// is a toolbar item with a title and a symbol, and none is drawn by hand. Unfolding opens the page out a little.
struct MainTabs: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var screen: ScreenKind?
    @State private var unfolds = 0

    var body: some View {
        TabView(selection: $model.tab) {
            NavigationStack { JobsView(model: model) }
                .tabItem { Label("Jobs", systemImage: "cpu") }
                .badge(model.response?.state.running ?? 0)
                .tag(AppTab.jobs)
            ClaudeView(model: model)
                .tabItem { Label("Claude", systemImage: "macwindow") }
                .tag(AppTab.claude)
            NavigationStack { SettingsView(model: model) }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(AppTab.settings)
        }
        .minimizingTabBar()
        .unfoldEffect(trigger: unfolds, enabled: !reduceMotion)
        .watchUnfolds($screen, $unfolds)
    }
}

struct PairView: View {
    @ObservedObject var model: AppModel
    @State private var address = UserDefaults.standard.string(forKey: "relay.url") ?? ""
    @State private var code = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField("deskwidget.example.com", text: $address)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("123 456", text: $code)
                    .keyboardType(.numberPad)
                    .font(.title3.monospacedDigit())
            } header: {
                Text("Server and code")
            } footer: {
                Text("On the PC, right-click DeskWidget's Computation window and choose Pair a phone…. It shows the server and a code that works once, for 10 minutes.")
            }
            Section {
                Button {
                    Task { await pair() }
                } label: {
                    HStack {
                        Text("Pair")
                        Spacer()
                        if working { ProgressView() }
                    }
                }
                .disabled(working || address.isEmpty || code.filter(\.isNumber).count != 6)
            }
            if let error {
                Section { Text(error).foregroundStyle(Palette.err) }
            }
        }
        .navigationTitle("DeskWidget")
    }

    private func pair() async {
        working = true
        defer { working = false }
        do {
            try await Relay.shared.pair(address: address, code: code)
            error = nil
            await model.didPair()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct JobsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        List {
            if let response = model.response {
                let jobs = response.jobs.sorted(by: JobsView.order)
                Section {
                    if jobs.isEmpty {
                        Text("Nothing is running.").foregroundStyle(.secondary)
                    }
                    ForEach(jobs) { job in
                        HStack(spacing: 8) {
                            JobLine(job: job)
                            if job.canPause { PauseButton(job: job, model: model) }
                            if job.wantsReview {
                                Button("Review") { Task { await model.openReview(job) } }
                                    .buttonStyle(.borderedProminent)
                                    .tint(Palette.warn)
                                    .foregroundStyle(.black)
                                    .disabled(model.asking.contains(job.id))
                                    .accessibilityLabel("Review \(job.title)")
                            }
                        }
                        .padding(.vertical, 4)
                        .swipeActions(edge: .trailing) {
                            if job.canPause {
                                Button {
                                    Task { await model.setPaused(job, !job.wantsPaused) }
                                } label: {
                                    job.wantsPaused ? Label("Continue", systemImage: "play.fill")
                                                    : Label("Pause", systemImage: "pause.fill")
                                }
                                .tint(job.wantsPaused ? Palette.ok : Palette.warn)
                            }
                        }
                    }
                } header: {
                    Text(response.state.summary)
                } footer: {
                    Text("Updated ") + Text(Date(timeIntervalSince1970: response.at), style: .relative) + Text(" ago")
                }
            } else if model.loading {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
            if let error = model.error {
                Section { Text(error).foregroundStyle(Palette.err) }
            }
        }
        .navigationTitle("Computation")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(model.loading)
                Button {
                    model.showActivity()
                } label: {
                    Label("Show on the Lock Screen", systemImage: "lock.iphone")
                }
                .disabled((model.response?.state.running ?? 0) == 0 || model.hasActivity)
            }
        }
        .refreshable { await model.refresh() }
        .fullScreenCover(item: $model.review, onDismiss: { Task { await model.refresh() } }) { review in
            ReviewScreen(review: review) { model.review = nil }
        }
        .task {
            await model.refresh()
            while !Task.isCancelled {   // while the list shows: progress, and "pausing…" turning into "paused"
                try? await Task.sleep(for: .seconds(10))
                await model.refresh(quietly: true)
            }
        }
    }

    /// Reviews first (they wait for the user), then running (oldest first), then queued, then finished (newest first).
    static func order(_ a: Job, _ b: Job) -> Bool {
        func rank(_ j: Job) -> Int { j.wantsReview ? -1 : j.isActive ? 0 : (j.state == "queued" ? 1 : 2) }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        if rank(a) == 2 { return (a.endedAt ?? 0) > (b.endedAt ?? 0) }
        return a.startedAt < b.startedAt
    }
}

/// Pause / Continue on a job that can pause: part of the row (not a menu item), 44 pt to tap.
struct PauseButton: View {
    let job: Job
    @ObservedObject var model: AppModel

    var body: some View {
        Button {
            Task { await model.setPaused(job, !job.wantsPaused) }
        } label: {
            ZStack {
                if model.asking.contains(job.id) {
                    ProgressView()
                } else {
                    Image(systemName: job.wantsPaused ? "play.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 28))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(job.wantsPaused ? Palette.ok : .white)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(model.asking.contains(job.id))
        .accessibilityLabel(job.wantsPaused ? "Continue \(job.title)" : "Pause \(job.title)")
    }
}

extension Job {
    /// Paused, or asked to: the button offers Continue.
    var wantsPaused: Bool { isPaused || pauseAsked == true }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @State private var confirmUnpair = false

    var body: some View {
        List {
            Section {
                LabeledContent("Server", value: Relay.shared.baseURL?.host() ?? "–")
                LabeledContent("Live Activities",
                               value: ActivityAuthorizationInfo().areActivitiesEnabled ? "On" : "Off")
            } footer: {
                if !ActivityAuthorizationInfo().areActivitiesEnabled {
                    Text("Turn them on in Settings → DeskWidget → Live Activities.")
                } else {
                    Text("A Live Activity starts by itself when a job starts. Show on the Lock Screen (on the Jobs tab) brings it back if it was swiped away.")
                }
            }
        }
        .navigationTitle("Settings")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    confirmUnpair = true
                } label: {
                    Label("Remove this pairing", systemImage: "iphone.slash")
                }
            }
        }
        .confirmationDialog("Remove this pairing?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task { await Relay.shared.unpair() }
            }
        } message: {
            Text("This phone stops getting the Live Activity and notifications until it's paired again.")
        }
    }
}
