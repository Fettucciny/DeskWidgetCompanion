import ActivityKit
import Foundation
import UIKit
import UserNotifications

/// Hands this phone's push tokens to the relay whenever iOS gives out new ones: the device token
/// (notifications), the push-to-start token (the relay starts the Live Activity) and each running
/// activity's update token. Started at launch, also when iOS wakes the app in the background just to
/// give it a token (after the relay pushed an activity to start).
@MainActor
final class Tokens {
    static let shared = Tokens()

    /// Debug builds (from Xcode) get Apple's sandbox pushes; TestFlight gets production.
    static var environment: String {
        #if DEBUG
        "development"
        #else
        "production"
        #endif
    }

    private let defaults = UserDefaults.standard
    private var watching = false
    private var observed: Set<String> = []
    private var retired: Set<String> = []   // older activities this app ended to keep one
    private var ended: Set<String> = []     // ended by iOS (or the relay): their later "dismissed" is no swipe

    private var pushToken: String? {
        get { defaults.string(forKey: "token.push") }
        set { defaults.set(newValue, forKey: "token.push") }
    }
    private var startToken: String? {
        get { defaults.string(forKey: "token.start") }
        set { defaults.set(newValue, forKey: "token.start") }
    }
    /// The activity the relay updates: its id and token.
    private var activity: (id: String, token: String)?

    func start() {
        guard !watching else { return }
        watching = true
        Task {
            for await data in Activity<ComputationAttributes>.pushToStartTokenUpdates {
                startToken = Tokens.hex(data)
                await send(["start_token": Tokens.hex(data)])
            }
        }
        Task {
            for await activity in Activity<ComputationAttributes>.activityUpdates {
                observe(activity)
            }
        }
        for activity in Activity<ComputationAttributes>.activities {
            observe(activity)
        }
    }

    /// After pairing, when the app opens, and when the relay wakes it to check (a background push): everything
    /// the relay should know, including whether an activity still shows. iOS ends one by itself (an app update,
    /// its own limits) without telling anyone, and APNs keeps accepting updates for it: only the app can tell.
    func sendAll() async {
        var body: [String: Any] = ["environment": Tokens.environment]
        if let pushToken { body["push_token"] = pushToken }
        if let startToken { body["start_token"] = startToken }
        let live = Activity<ComputationAttributes>.activities.filter {
            !retired.contains($0.id) && ($0.activityState == .active || $0.activityState == .stale)
        }
        if let shown = live.last {
            observe(shown)
            if let data = shown.pushToken {
                activity = (shown.id, Tokens.hex(data))
                body["activity"] = ["id": shown.id, "token": Tokens.hex(data)]
            }
        } else {
            activity = nil
            body["activity_gone"] = true
        }
        await send(body)
    }

    func didRegister(_ token: Data) {
        let hex = Tokens.hex(token)
        guard hex != pushToken || !Relay.shared.isPaired else { return }
        pushToken = hex
        Task { await send(["push_token": hex]) }
    }

    /// Asks for notification permission once, then registers with Apple (-> didRegister).
    func enableNotifications() async {
        let center = UNUserNotificationCenter.current()
        var settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            settings = await center.notificationSettings()
        }
        if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
            UIApplication.shared.registerForRemoteNotifications()
        }
    }

    /// The app can start the activity itself (if the relay's push-to-start didn't, or it was swiped away).
    func showActivity(_ state: ComputationAttributes.ContentState) throws {
        if hasActivity { return }  // the relay's push-to-start may have just brought one
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(600))
        let started = try Activity<ComputationAttributes>.request(attributes: ComputationAttributes(title: "Computation"),
                                           content: content, pushType: .token)
        observe(started)
    }

    /// After unpairing: nothing would update it any more.
    func endActivities() {
        for activity in Activity<ComputationAttributes>.activities {
            retired.insert(activity.id)
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        activity = nil
    }

    var hasActivity: Bool {
        Activity<ComputationAttributes>.activities.contains { $0.activityState == .active || $0.activityState == .stale }
    }

    /// Only one activity at a time: the newest. Older ones are ended here, quietly (not "swiped away").
    private func observe(_ activity: Activity<ComputationAttributes>) {
        guard !observed.contains(activity.id), !retired.contains(activity.id) else { return }
        observed.insert(activity.id)
        for other in Activity<ComputationAttributes>.activities
        where other.id != activity.id && !retired.contains(other.id)
            && (other.activityState == .active || other.activityState == .stale) {
            retired.insert(other.id)
            if self.activity?.id == other.id { self.activity = nil }
            Task { await other.end(nil, dismissalPolicy: .immediate) }
        }
        Task {
            for await data in activity.pushTokenUpdates {
                if retired.contains(activity.id) { break }
                let hex = Tokens.hex(data)
                self.activity = (activity.id, hex)
                await send(["environment": Tokens.environment, "activity": ["id": activity.id, "token": hex]])
            }
        }
        Task {
            for await state in activity.activityStateUpdates {
                guard state == .dismissed || state == .ended else { continue }
                let wasEnded = ended.contains(activity.id)
                if state == .ended { ended.insert(activity.id) }
                guard !retired.contains(activity.id), !(state == .dismissed && wasEnded) else { continue }
                let tracked = self.activity?.id == activity.id
                if tracked { self.activity = nil }
                if state == .ended {
                    // named by id: the relay drops it only if it is the one it updates (not one it replaced),
                    // then starts a new one while jobs run
                    await send(["activity_gone": activity.id])
                } else if tracked {
                    // swiped away: the relay waits for a new job before showing one again
                    await send(["activity": NSNull()])
                }
            }
        }
    }

    private func send(_ body: [String: Any]) async {
        guard Relay.shared.isPaired else { return }  // kept; sent by sendAll() after pairing
        // a few seconds of background time, in case iOS woke the app only for this
        let task = UIApplication.shared.beginBackgroundTask(withName: "tokens")
        defer { UIApplication.shared.endBackgroundTask(task) }
        try? await Relay.shared.updateDevice(body)
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
