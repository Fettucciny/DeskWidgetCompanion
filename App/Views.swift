import ActivityKit
import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var paired = Relay.shared.isPaired
    @Published var response: JobsResponse?
    @Published var error: String?
    @Published var loading = false
    @Published var hasActivity = false

    init() {
        NotificationCenter.default.addObserver(forName: Relay.unpairedNotice, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.paired = false
                self?.response = nil
            }
        }
    }

    func refresh() async {
        guard paired else { return }
        loading = true
        defer { loading = false }
        do {
            response = try await Relay.shared.jobs()
            error = nil
        } catch {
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
        NavigationStack {
            if model.paired {
                JobsView(model: model)
            } else {
                PairView(model: model)
            }
        }
        .task {
            if model.paired { await Tokens.shared.sendAll() }
        }
        .onChange(of: phase) { _, phase in
            guard phase == .active, model.paired else { return }
            Task {
                await Tokens.shared.sendAll()
                await model.refresh()
            }
        }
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
    @State private var confirmUnpair = false

    var body: some View {
        List {
            if let response = model.response {
                let jobs = response.jobs.sorted(by: JobsView.order)
                Section {
                    if jobs.isEmpty {
                        Text("Nothing is running.").foregroundStyle(.secondary)
                    }
                    ForEach(jobs) { job in
                        JobLine(job: job).padding(.vertical, 4)
                    }
                } header: {
                    Text(response.state.summary)
                } footer: {
                    Text("Updated ") + Text(Date(timeIntervalSince1970: response.at), style: .relative) + Text(" ago")
                }
                if response.state.running > 0 && !model.hasActivity {
                    Section {
                        Button("Show on the Lock Screen") { model.showActivity() }
                    } footer: {
                        Text("A Live Activity starts by itself when a job starts. This brings it back if it was swiped away.")
                    }
                }
            } else if model.loading {
                HStack { Spacer(); ProgressView(); Spacer() }
            }
            if let error = model.error {
                Section { Text(error).foregroundStyle(Palette.err) }
            }
            Section {
                if !ActivityAuthorizationInfo().areActivitiesEnabled {
                    Text("Live Activities are off for DeskWidget: Settings → DeskWidget → Live Activities.")
                        .foregroundStyle(Palette.warn)
                }
                Button("Remove this pairing", role: .destructive) { confirmUnpair = true }
            }
        }
        .navigationTitle("Computation")
        .refreshable { await model.refresh() }
        .task { await model.refresh() }
        .confirmationDialog("Remove this pairing?", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                Task { await Relay.shared.unpair() }
            }
        } message: {
            Text("This phone stops getting the Live Activity and notifications until it's paired again.")
        }
    }

    /// Running first (oldest first), then queued, then finished (newest first).
    static func order(_ a: Job, _ b: Job) -> Bool {
        func rank(_ j: Job) -> Int { j.isActive ? 0 : (j.state == "queued" ? 1 : 2) }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        if rank(a) == 2 { return (a.endedAt ?? 0) > (b.endedAt ?? 0) }
        return a.startedAt < b.startedAt
    }
}
