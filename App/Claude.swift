import LocalAuthentication
import SwiftUI

/// The Claude app's window on the PC, to see and control: the PC's own page (DeskWidget's assets/claude.html), as for the
/// reviews. Whoever controls Claude controls the PC, so it asks for Face ID, again each time the app was left. The page
/// exists only while this tab shows: the PC sends nothing otherwise.
struct ClaudeView: View {
    @ObservedObject var model: AppModel
    @Environment(\.scenePhase) private var phase
    @State private var unlocked = false
    @State private var url: URL?
    @State private var failure: String?
    @State private var tries = 0
    @StateObject private var menu = PageMenu()

    private var shows: Bool { model.tab == .claude && phase != .background }

    var body: some View {
        NavigationStack {
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("Claude isn't showing", systemImage: "macwindow")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try again") { tries += 1 }.buttonStyle(.borderedProminent)
                    }
                } else if let url, shows {
                    PageWeb(url: url, gone: "This page is no longer valid.", menu: menu, failure: $failure) { tries += 1 }
                        .id(url)
                        .ignoresSafeArea(.keyboard)   // the page makes room for the keyboard itself
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                PageMenuItems(items: menu.items, tap: menu.tap)
                ToolbarItem(placement: .primaryAction) {
                    Button { tries += 1 } label: { Label("Reload", systemImage: "arrow.clockwise") }
                }
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { unlocked = false }
        }
        .task(id: Visit(shows: shows, tries: tries)) { await open() }
    }

    private struct Visit: Equatable {
        let shows: Bool
        let tries: Int
    }

    private func open() async {
        url = nil
        menu.items = []
        failure = nil
        guard shows else { return }
        do {
            if !unlocked {
                unlocked = try await LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                                                                localizedReason: "See and control Claude on your PC")
            }
            url = try await Relay.shared.claudeURL()
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}
