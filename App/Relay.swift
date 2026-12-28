import Foundation
import Security
import UIKit

/// The relay on the home server (docs/PROTOCOL.md): pairing, the phone's tokens, the job list.
/// Its address and this phone's id live in UserDefaults; the token from pairing in the Keychain.
final class Relay {
    static let shared = Relay()
    static let unpairedNotice = Notification.Name("RelayUnpaired")

    private let defaults = UserDefaults.standard
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 15
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    var baseURL: URL? {
        defaults.string(forKey: "relay.url").flatMap(URL.init(string:))
    }

    var isPaired: Bool { baseURL != nil && Keychain.read("relay.token") != nil }

    /// Made once per install; pairing again with it replaces this phone's old entry.
    var deviceID: String {
        if let id = defaults.string(forKey: "relay.device") { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: "relay.device")
        return id
    }

    /// "deskwidget.example.com" -> "https://deskwidget.example.com"
    static func normalise(_ text: String) -> URL? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.isEmpty { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    // MARK: calls

    func pair(address: String, code: String) async throws {
        guard let url = Relay.normalise(address) else { throw RelayError("That address doesn't look right.") }
        let digits = code.filter(\.isNumber)
        let name = await MainActor.run { UIDevice.current.name }
        let body: [String: Any] = ["code": digits, "device_id": deviceID, "name": name]
        let (data, status) = try await send("POST", url.appendingPathComponent("v1/pair"), body: body, token: nil)
        if status == 403 { throw RelayError("That code didn't work. Codes work once, for 10 minutes.") }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String
        else { throw RelayError("The relay answered \(status).") }
        defaults.set(url.absoluteString, forKey: "relay.url")
        Keychain.write("relay.token", token)
    }

    func jobs() async throws -> JobsResponse {
        let data = try await authorised("GET", "v1/jobs", body: nil)
        return try JSONDecoder().decode(JobsResponse.self, from: data)
    }

    /// PUT /v1/device with any of: environment, push_token, start_token, activity.
    func updateDevice(_ body: [String: Any]) async throws {
        _ = try await authorised("PUT", "v1/device", body: body)
    }

    /// Ask a job that can pause to wait (`pause`) or to go on. The relay hands it to DeskWidget, which
    /// passes it to the job; the job stops at its next report.
    func pause(_ jobID: String, _ pause: Bool) async throws {
        _ = try await authorised("POST", "v1/jobs/pause", body: ["id": jobID, "pause": pause])
    }

    /// The address of a job's review page (the PC's own page, through the relay). It holds a secret: this phone's, for a day.
    func reviewURL(_ jobID: String) async throws -> URL {
        try await pageURL("v1/reviews", ["id": jobID])
    }

    /// The address of the page with the PC's Claude window: this phone's, until it isn't used for 5 minutes.
    func claudeURL() async throws -> URL {
        try await pageURL("v1/claude", [:])
    }

    private func pageURL(_ call: String, _ body: [String: Any]) async throws -> URL {
        let data = try await authorised("POST", call, body: body)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = json["path"] as? String, let base = baseURL,
              let url = URL(string: base.absoluteString + "/" + path)
        else { throw RelayError("The relay's answer can't be read.") }
        return url
    }

    func unpair() async {
        _ = try? await authorised("DELETE", "v1/device", body: nil)
        forget()
    }

    func forget() {
        Keychain.delete("relay.token")
        NotificationCenter.default.post(name: Relay.unpairedNotice, object: nil)
    }

    // MARK: plumbing

    private func authorised(_ method: String, _ path: String, body: [String: Any]?) async throws -> Data {
        guard let base = baseURL, let token = Keychain.read("relay.token") else { throw RelayError("Not paired.") }
        let (data, status) = try await send(method, base.appendingPathComponent(path), body: body, token: token)
        if status == 401 {
            forget()
            throw RelayError("The relay no longer knows this phone. Pair it again.")
        }
        guard (200..<300).contains(status) else { throw RelayError("The relay answered \(status).") }
        return data
    }

    private func send(_ method: String, _ url: URL, body: [String: Any]?, token: String?) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("DeskWidget-iOS", forHTTPHeaderField: "User-Agent")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, response) = try await session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            throw RelayError("Couldn't reach the relay (\(error.localizedDescription)).")
        }
    }
}

struct JobsResponse: Decodable {
    var state: ComputationAttributes.ContentState
    var jobs: [Job]
    var at: Double
}

struct RelayError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A few generic-password items for this app.
enum Keychain {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.fettucciny.deskwidget",
         kSecAttrAccount as String: key]
    }

    static func read(_ key: String) -> String? {
        var q = query(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ key: String, _ value: String) {
        delete(key)
        var q = query(key)
        q[kSecValueData as String] = Data(value.utf8)
        // readable after the first unlock: iOS may wake the app in the background with a new token
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func delete(_ key: String) {
        SecItemDelete(query(key) as CFDictionary)
    }
}
